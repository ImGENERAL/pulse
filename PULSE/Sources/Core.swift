import BackgroundTasks
import Foundation
import UIKit
import UserNotifications
import WebKit

/// Glue between the strap, Apple Health, saved state, the PC hub and the PULSE screens (web view).
final class Core: NSObject, WKScriptMessageHandler {
    static let shared = Core()
    static let refreshID = "com.pulse.refresh"

    let strap = StrapManager()
    let health = HealthManager()
    let inbox = GlucoseInbox()
    let dexcom = DexcomShare()
    let hevy = HevySync()
    private var ticker: Timer?
    weak var web: WKWebView?
    private var pageReady = false
    private var pendingDays = Set<String>()
    private var pendingGlucose: [[Double]] = []
    private var uploadWork: DispatchWorkItem?

    private let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var stateURL: URL { docs.appendingPathComponent("pulse-state.json") }
    private var hubURL: String { UserDefaults.standard.string(forKey: "hubURL") ?? "" }
    private var hubCode: String { UserDefaults.standard.string(forKey: "hubCode") ?? "" }

    func start() {
        pendingDays = Set(UserDefaults.standard.stringArray(forKey: "pendingDays") ?? [])
        strap.onStatus = { [weak self] s in self?.send(["type": "strapStatus", "status": s]) }
        strap.onDaysChanged = { [weak self] keys in
            guard let self else { return }
            self.pendingDays.formUnion(keys); self.savePending(); self.pushDays()
        }
        strap.onLive = { [weak self] bpm, rr in self?.send(["type": "live", "bpm": bpm, "rr": rr]) }
        health.onGlucose = { [weak self] rows in
            guard let self else { return }
            self.pendingGlucose.append(contentsOf: rows); self.pushGlucose()
        }
        health.onWorkouts = { [weak self] items in self?.send(["type": "healthWorkouts", "items": items]) }
        health.onSteps = { [weak self] days in self?.send(["type": "steps", "days": days]) }
        health.onStatus = { [weak self] s in self?.send(["type": "healthStatus", "status": s]) }
        dexcom.onReadings = { [weak self] rows, trend in
            guard let self else { return }
            self.pendingGlucose.append(contentsOf: rows); self.pushGlucose()
            self.send(["type": "glucoseLive", "v": self.dexcom.lastValue, "t": self.dexcom.lastTime, "trend": trend])
            GlucoseAlerts.check(value: self.dexcom.lastValue, at: self.dexcom.lastTime, trend: trend)
        }
        dexcom.onStatus = { [weak self] in self?.sendIntegrations() }
        hevy.onWorkouts = { [weak self] items in self?.send(["type": "hevyWorkouts", "items": items]) }
        hevy.onStatus = { [weak self] in self?.sendIntegrations() }
        strap.onWake = { [weak self] in self?.tick() }
        ticker = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        inbox.ensureFolder()
        strap.start()
    }

    /// Runs every minute while awake and on every strap wake-up in the background.
    func tick() {
        let app = UIApplication.shared
        var bg: UIBackgroundTaskIdentifier = .invalid
        bg = app.beginBackgroundTask(withName: "pulse.tick") { app.endBackgroundTask(bg); bg = .invalid }
        dexcom.poll {
            if bg != .invalid { app.endBackgroundTask(bg); bg = .invalid }
        }
        hevy.sync()
        if app.applicationState == .active { strap.syncIfDue(minutes: 3) }
    }

    func sendIntegrations() {
        send(["type": "integrations", "dexcom": dexcom.status(), "hevy": hevy.status(), "alerts": GlucoseAlerts.cfg])
    }

    // MARK: background refresh

    func registerBackground() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Core.refreshID, using: nil) { task in
            Core.shared.handleRefresh(task as! BGAppRefreshTask)
        }
    }

    func scheduleRefresh() {
        let r = BGAppRefreshTaskRequest(identifier: Core.refreshID)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    private func handleRefresh(_ task: BGAppRefreshTask) {
        scheduleRefresh()
        let group = DispatchGroup()
        group.enter(); strap.syncNow(manual: false) { group.leave() }
        group.enter(); health.fetchAll { group.leave() }
        group.enter(); dexcom.poll(force: true) { group.leave() }
        task.expirationHandler = { task.setTaskCompleted(success: false) }
        group.notify(queue: .main) { [weak self] in
            self?.uploadToHub { task.setTaskCompleted(success: true) }
        }
    }

    // MARK: state saved by the page

    func injectedStateScript() -> String {
        var js = "window.__PULSE_NATIVE__=true;"
        if let d = try? Data(contentsOf: stateURL), let s = String(data: d, encoding: .utf8) {
            js += "window.__PULSE_STATE__=" + s.replacingOccurrences(of: "</", with: "<\\/") + ";"
        }
        return js
    }

    private func saveState(_ json: String) {
        try? json.data(using: .utf8)?.write(to: stateURL, options: .atomic)
        uploadWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.uploadToHub(nil) }
        uploadWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
    }

    // MARK: page bridge

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let body = m.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            pageReady = true
            send(["type": "strapStatus", "status": strap.status()])
            send(["type": "hub", "url": hubURL, "code": hubCode])
            send(["type": "healthStatus", "status": health.status()])
            pushDays(); pushGlucose()
            sendIntegrations(); tick()
            scanInbox()
            pullQuickLogs()
            health.connect()
        case "save":
            if let json = body["json"] as? String { saveState(json) }
        case "ackDays":
            if let keys = body["days"] as? [String] { pendingDays.subtract(keys); savePending() }
        case "syncStrap": strap.syncNow(manual: true)
        case "pairStrap": strap.forgetAndScan()
        case "live": strap.setLive((body["on"] as? Bool) ?? false)
        case "rewind":
            UserDefaults.standard.set((body["pages"] as? Int) ?? 0, forKey: "rewindPages")
            strap.syncNow(manual: true)
        case "rebuildStrap": strap.rebuildFromRaw()
        case "dexcomLogin":
            dexcom.configure(user: body["user"] as? String ?? "", pass: body["pass"] as? String ?? "", region: body["region"] as? String ?? "ous")
            sendIntegrations()
        case "dexcomLogout": dexcom.logout(); sendIntegrations()
        case "dexcomPoll": dexcom.poll(force: true)
        case "hevyKey": hevy.setKey(body["key"] as? String); sendIntegrations()
        case "hevySync": hevy.sync(force: true, pages: (body["pages"] as? Int) ?? 3)
        case "glucoseAlerts":
            var c = GlucoseAlerts.cfg
            for k in ["on", "low", "urgent", "high"] { if let v = body[k] { c[k] = v } }
            UserDefaults.standard.set(c, forKey: "gAlerts"); sendIntegrations()
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        case "resendStrap":
            pendingDays.formUnion(strap.store.allKeys()); savePending(); pushDays()
        case "syncHealth", "connectHealth": health.connect(force: true); scanInbox()
        case "openFiles": if let u = URL(string: "shareddocuments://") { UIApplication.shared.open(u) }
        case "openShortcuts": if let u = URL(string: "shortcuts://") { UIApplication.shared.open(u) }
        case "openSettings":
            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
        case "haptic":
            let style: UIImpactFeedbackGenerator.FeedbackStyle = (body["style"] as? String) == "heavy" ? .heavy : (body["style"] as? String) == "light" ? .light : .medium
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        case "hub":
            UserDefaults.standard.set((body["url"] as? String ?? "").trimmingCharacters(in: .whitespaces), forKey: "hubURL")
            UserDefaults.standard.set((body["code"] as? String ?? "").trimmingCharacters(in: .whitespaces), forKey: "hubCode")
            uploadToHub(nil)
        case "uploadNow": uploadToHub(nil)
        case "share": share()
        case "shareRaw": shareRaw()
        case "strapAlarm":
            if let q = body["queue"] as? [Double] { strap.smart.setQueue(q.map { $0 / 1000 }) }
            strap.smart.configure(["mode": body["mode"] as? String ?? "exact", "window": body["window"] as? Double ?? 30, "need": body["need"] as? Double ?? 480])
            if let t = body["t"] as? Double { strap.setAlarm(unix: UInt32(t / 1000)) }
        case "buzzTest": strap.buzzTest((body["kind"] as? String) ?? "c")
        case "widget": if let j = body["json"] as? String { Extras.saveWidget(j) }
        case "schedule":
            let items = (body["items"] as? [[String: Any]]) ?? []
            Extras.askNotifications { [weak self] st in
                self?.send(["type": "notifStatus", "status": st])
                if st == "on" { Extras.schedule(items) }
            }
        case "openClock": if let u = URL(string: "clock-alarm://") { UIApplication.shared.open(u) }
        default: break
        }
    }

    private func savePending() { UserDefaults.standard.set(Array(pendingDays), forKey: "pendingDays") }

    private func pushDays() {
        guard pageReady, !pendingDays.isEmpty else { return }
        var days: [String: Any] = [:]
        for k in pendingDays.sorted().suffix(40) { if let d = strap.store.load(k) { days[k] = d } }
        send(["type": "strapDays", "days": days])
    }

    func pullQuickLogs() {
        guard pageReady else { return }
        let items = Extras.takeQuickLogs()
        if !items.isEmpty { send(["type": "quickLogs", "items": items]) }
    }

    func scanInbox() {
        let rows = inbox.scan()
        if !rows.isEmpty { pendingGlucose.append(contentsOf: rows); pushGlucose() }
        send(["type": "inboxStatus", "status": inbox.status()])
    }

    private func pushGlucose() {
        guard pageReady, !pendingGlucose.isEmpty else { return }
        let rows = pendingGlucose; pendingGlucose = []
        send(["type": "glucose", "readings": rows])
    }

    func send(_ obj: [String: Any]) {
        guard let web, pageReady || obj["type"] as? String == "strapStatus",
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.pulseNative&&window.pulseNative.receive(\(s))", completionHandler: nil)
    }

    // MARK: PC hub (same Wi-Fi, or anywhere through Tailscale)

    func uploadToHub(_ done: (() -> Void)?) {
        guard !hubURL.isEmpty, let url = URL(string: hubURL.hasSuffix("/") ? hubURL + "upload" : hubURL + "/upload"),
              let body = try? Data(contentsOf: stateURL) else { done?(); return }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(hubCode, forHTTPHeaderField: "X-Pulse-Code")
        req.httpBody = body
        let bg = UIApplication.shared.beginBackgroundTask(withName: "pulse-upload", expirationHandler: nil)
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                self?.send(["type": "hubResult", "ok": code == 200, "code": code, "error": err?.localizedDescription ?? "", "at": Date().timeIntervalSince1970 * 1000])
                UIApplication.shared.endBackgroundTask(bg)
                done?()
            }
        }.resume()
    }

    private func shareRaw() {
        var items: [Any] = strap.rawFiles()
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-backup.json")
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: stateURL, to: copy)
            items.append(copy)
        }
        let info = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-strap-status.json")
        if let d = try? JSONSerialization.data(withJSONObject: strap.status(), options: .prettyPrinted) { try? d.write(to: info); items.append(info) }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        let root = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        vc.popoverPresentationController?.sourceView = root?.view
        root?.present(vc, animated: true)
    }

    private func share() {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-backup-\(f.string(from: Date())).json")
        guard let raw = try? Data(contentsOf: stateURL),
              let state = try? JSONSerialization.jsonObject(with: raw),
              let wrapped = try? JSONSerialization.data(withJSONObject: ["pulse": 1, "exported": Date().description, "data": state]) else { return }
        try? wrapped.write(to: out, options: .atomic)
        let vc = UIActivityViewController(activityItems: [out], applicationActivities: nil)
        let root = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        vc.popoverPresentationController?.sourceView = root?.view
        root?.present(vc, animated: true)
    }
}
