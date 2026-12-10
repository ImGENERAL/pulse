import Foundation
import Security
import UserNotifications

// MARK: - Keychain (passwords and API keys never go into the page's saved data)

enum Keychain {
    static func set(_ key: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecAttrService as String: "pulse"]
        SecItemDelete(q as CFDictionary)
        guard let v = value, !v.isEmpty, let d = v.data(using: .utf8) else { return }
        var add = q
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecAttrService as String: "pulse",
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

private func jsonRequest(_ url: String, method: String = "POST", body: [String: Any]? = nil, headers: [String: String] = [:]) -> URLRequest? {
    guard let u = URL(string: url) else { return nil }
    var r = URLRequest(url: u, timeoutInterval: 25)
    r.httpMethod = method
    r.setValue("application/json", forHTTPHeaderField: "Accept")
    if method == "POST" { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    if let b = body { r.httpBody = try? JSONSerialization.data(withJSONObject: b) } else if method == "POST" { r.httpBody = Data() }
    return r
}

// MARK: - Dexcom Share (the same live feed the Dexcom Follow app uses)

final class DexcomShare {
    static let appId = "d89443d2-327c-4a6f-89e5-496bbb0317db"
    static let trends = ["None", "DoubleUp", "SingleUp", "FortyFiveUp", "Flat", "FortyFiveDown", "SingleDown", "DoubleDown", "NotComputable", "RateOutOfRange"]

    var onReadings: (([[Double]], String) -> Void)?
    var onStatus: (() -> Void)?
    private var session: String?
    private var busy = false
    private var lastPoll = Date.distantPast
    private(set) var lastError = ""
    private(set) var lastValue = 0.0, lastTime = 0.0, lastTrend = ""
    private(set) var total = 0

    private let d = UserDefaults.standard
    var region: String { d.string(forKey: "dxRegion") ?? "ous" }
    var user: String? { Keychain.get("dxUser") }
    var connected: Bool { user != nil && Keychain.get("dxPass") != nil }

    private var base: String {
        switch region {
        case "us": return "https://share2.dexcom.com"
        case "jp": return "https://share.dexcom.jp"
        default: return "https://shareous1.dexcom.com"
        }
    }

    func status() -> [String: Any] {
        ["connected": connected, "user": user ?? "", "region": region, "error": lastError, "value": lastValue,
         "time": lastTime, "trend": lastTrend, "total": total, "lastPoll": lastPoll == .distantPast ? 0 : lastPoll.timeIntervalSince1970 * 1000]
    }

    func configure(user: String, pass: String, region: String) {
        Keychain.set("dxUser", user.trimmingCharacters(in: .whitespaces))
        Keychain.set("dxPass", pass)
        d.set(region, forKey: "dxRegion")
        session = nil; lastError = ""
        poll(force: true)
    }

    func logout() {
        Keychain.set("dxUser", nil); Keychain.set("dxPass", nil)
        session = nil; lastError = ""; lastValue = 0; lastTime = 0
        onStatus?()
    }

    func poll(force: Bool = false, done: (() -> Void)? = nil) {
        guard connected, !busy else { done?(); return }
        if !force && Date().timeIntervalSince(lastPoll) < 240 { done?(); return }
        busy = true; lastPoll = Date()
        let finish: () -> Void = { [weak self] in DispatchQueue.main.async { self?.busy = false; self?.onStatus?(); done?() } }
        if let s = session { read(s, retry: true, finish) } else { login { [weak self] sid in
            guard let self, let sid else { finish(); return }
            self.read(sid, retry: false, finish)
        } }
    }

    private func call(_ path: String, _ body: [String: Any]?, _ cb: @escaping (Data?, Int) -> Void) {
        guard let r = jsonRequest(base + path, body: body, headers: ["User-Agent": "Dexcom Share/3.0.2.11 CFNetwork/711.2.23 Darwin/14.0.0"]) else { cb(nil, 0); return }
        URLSession.shared.dataTask(with: r) { data, resp, _ in cb(data, (resp as? HTTPURLResponse)?.statusCode ?? 0) }.resume()
    }

    private func unquote(_ d: Data?) -> String? {
        guard let d, let s = String(data: d, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
        return t.count == 36 && t != "00000000-0000-0000-0000-000000000000" ? t : nil
    }

    private func errorText(_ d: Data?, _ code: Int) -> String {
        if let d, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            let c = o["Code"] as? String ?? ""
            if c.contains("AccountPasswordInvalid") || c.contains("AuthenticateAccountNotFound") { return "Wrong Dexcom username or password." }
            if c.contains("MaxAttempts") { return "Too many tries. Dexcom locked logins for a few minutes." }
            if c.contains("SessionNotValid") || c.contains("SessionIdNotFound") { return "session" }
            if let m = o["Message"] as? String { return m }
        }
        return code == 0 ? "No internet connection." : "Dexcom answered \(code)."
    }

    private func login(_ cb: @escaping (String?) -> Void) {
        guard let u = user, let p = Keychain.get("dxPass") else { cb(nil); return }
        call("/ShareWebServices/Services/General/AuthenticatePublisherAccount", ["accountName": u, "password": p, "applicationId": DexcomShare.appId]) { [weak self] data, code in
            guard let self else { return }
            guard let acc = self.unquote(data) else { self.lastError = self.errorText(data, code); cb(nil); return }
            self.call("/ShareWebServices/Services/General/LoginPublisherAccountById", ["accountId": acc, "password": p, "applicationId": DexcomShare.appId]) { data2, code2 in
                guard let sid = self.unquote(data2) else { self.lastError = self.errorText(data2, code2); cb(nil); return }
                self.session = sid; cb(sid)
            }
        }
    }

    private func read(_ sid: String, retry: Bool, _ finish: @escaping () -> Void) {
        call("/ShareWebServices/Services/Publisher/ReadPublisherLatestGlucoseValues?sessionId=\(sid)&minutes=1440&maxCount=288", nil) { [weak self] data, code in
            guard let self else { return }
            guard code == 200, let data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                let e = self.errorText(data, code)
                if retry && (e == "session" || code == 500) {
                    self.session = nil
                    self.login { sid2 in if let sid2 { self.read(sid2, retry: false, finish) } else { finish() } }
                    return
                }
                self.lastError = e == "session" ? "Dexcom session expired." : e
                finish(); return
            }
            var rows: [[Double]] = []
            var newest = (0.0, 0.0, "")
            for o in arr {
                guard let wt = o["WT"] as? String ?? o["ST"] as? String, let v = (o["Value"] as? NSNumber)?.doubleValue else { continue }
                let digits = wt.components(separatedBy: CharacterSet.decimalDigits.inverted).first { $0.count >= 12 } ?? ""
                guard let ms = Double(digits), v >= 20, v <= 500 else { continue }
                rows.append([ms, v])
                var tr = ""
                if let s = o["Trend"] as? String { tr = s } else if let n = (o["Trend"] as? NSNumber)?.intValue, n >= 0, n < DexcomShare.trends.count { tr = DexcomShare.trends[n] }
                if ms > newest.0 { newest = (ms, v, tr) }
            }
            self.lastError = arr.isEmpty ? "Dexcom sent no readings for the last 24 h. Is Share turned on in the Dexcom ONE+ app?" : ""
            if newest.0 > 0 { self.lastTime = newest.0; self.lastValue = newest.1; self.lastTrend = newest.2 }
            self.total = rows.count
            DispatchQueue.main.async { if !rows.isEmpty { self.onReadings?(rows, newest.2) } }
            finish()
        }
    }
}

// MARK: - Hevy (workouts with exercises, sets, reps and weight)

final class HevySync {
    var onWorkouts: (([[String: Any]]) -> Void)?
    var onStatus: (() -> Void)?
    private var busy = false
    private(set) var lastError = ""
    private(set) var lastSync = 0.0
    private(set) var count = 0
    var connected: Bool { Keychain.get("hevyKey") != nil }

    func status() -> [String: Any] { ["connected": connected, "error": lastError, "lastSync": lastSync, "count": count] }

    func setKey(_ k: String?) {
        Keychain.set("hevyKey", k?.trimmingCharacters(in: .whitespacesAndNewlines))
        lastError = ""; lastSync = 0
        if connected { sync(force: true) } else { onStatus?() }
    }

    func sync(force: Bool = false, pages: Int = 3) {
        guard let key = Keychain.get("hevyKey"), !busy else { return }
        if !force && Date().timeIntervalSince1970 * 1000 - lastSync < 30 * 60 * 1000 { return }
        busy = true
        var all: [[String: Any]] = []
        func page(_ n: Int) {
            guard let r = jsonRequest("https://api.hevyapp.com/v1/workouts?page=\(n)&pageSize=10", method: "GET", headers: ["api-key": key]) else { done(); return }
            URLSession.shared.dataTask(with: r) { [weak self] data, resp, _ in
                guard let self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.lastError = code == 401 || code == 403 ? "Hevy did not accept the API key. It needs Hevy Pro." : code == 0 ? "No internet connection." : "Hevy answered \(code)."
                    done(); return
                }
                let ws = o["workouts"] as? [[String: Any]] ?? []
                all.append(contentsOf: ws)
                let pc = (o["page_count"] as? NSNumber)?.intValue ?? 1
                if n < min(pages, pc) && !ws.isEmpty { page(n + 1) } else { self.lastError = ""; done() }
            }.resume()
        }
        func done() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                if !all.isEmpty { self.lastSync = Date().timeIntervalSince1970 * 1000; self.count = all.count; self.onWorkouts?(all) }
                self.onStatus?()
            }
        }
        page(1)
    }
}

// MARK: - Glucose alerts (low, urgent low, predicted low, high)

enum GlucoseAlerts {
    static var cfg: [String: Any] { UserDefaults.standard.dictionary(forKey: "gAlerts") ?? ["on": true, "low": 70, "urgent": 55, "high": 250] }

    static func check(value v: Double, at ms: Double, trend: String) {
        let c = cfg
        guard (c["on"] as? Bool) ?? true else { return }
        guard Date().timeIntervalSince1970 * 1000 - ms < 15 * 60 * 1000 else { return }
        let low = (c["low"] as? NSNumber)?.doubleValue ?? 70
        let urgent = (c["urgent"] as? NSNumber)?.doubleValue ?? 55
        let high = (c["high"] as? NSNumber)?.doubleValue ?? 250
        let arrows: [String: String] = ["DoubleUp": "⇈", "SingleUp": "↑", "FortyFiveUp": "↗", "Flat": "→", "FortyFiveDown": "↘", "SingleDown": "↓", "DoubleDown": "⇊"]
        let drops: [String: Double] = ["FortyFiveDown": 30, "SingleDown": 50, "DoubleDown": 70]
        let arrow: String = arrows[trend] ?? ""
        let drop20: Double = drops[trend] ?? 0
        let val: String = "\(Int(v)) mg/dL \(arrow)"
        let lowTxt: String = String(Int(low)), highTxt: String = String(Int(high))
        if v <= urgent { fire("urgent", 10, "Urgent low: \(val)", "Take fast sugar now and re-check in 15 minutes.") }
        else if v <= low { fire("low", 20, "Low glucose: \(val)", "Take 15 g of fast carbs, then re-check in 15 minutes.") }
        else if drop20 > 0 && v - drop20 <= low { fire("predict", 25, "Going low soon: \(val)", "At this speed you could be under \(lowTxt) in about 20 minutes.") }
        else if v >= high { fire("high", 60, "High glucose: \(val)", "Above \(highTxt). Water, a walk, and follow your care plan.") }
    }

    private static func fire(_ kind: String, _ minutesBetween: Double, _ title: String, _ body: String) {
        let d = UserDefaults.standard
        let key = "gAlertLast-" + kind
        let last = d.double(forKey: key)
        let now = Date().timeIntervalSince1970
        guard now - last > minutesBetween * 60 else { return }
        d.set(now, forKey: key)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let n = UNMutableNotificationContent()
            n.title = title; n.body = body; n.sound = .default
            if #available(iOS 15.0, *) { n.interruptionLevel = .timeSensitive }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pulse.g." + kind + "\(Int(now))", content: n, trigger: nil))
        }
    }
}
