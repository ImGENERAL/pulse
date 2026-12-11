import CoreBluetooth
import Foundation
import UIKit

/// Keeps a Bluetooth link to the WHOOP strap, pulls its history and streams live heart rate.
final class StrapManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum State: String { case off, scanning, connecting, connected, syncing, idle }

    var onStatus: (([String: Any]) -> Void)?
    var onDaysChanged: (([String]) -> Void)?
    var onWake: (() -> Void)?
    private var lastWake = Date.distantPast
    var onLive: ((Int, [Int]) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var cmdChar: CBCharacteristic?
    private var gen: Gen = .g5
    private var notifyPending = 0
    private var buf: [UInt8] = []
    private var seq: UInt8 = 57
    private var syncState = "idle"
    private var page: UInt32 = 0
    private var bursts = 0
    private var badCRC = 0
    private var kinds: [UInt8: Int] = [:]
    private var lastRx = Date()
    private var lastHist = Date()
    private var syncStart = Date()
    private var rxBytes = 0
    private var diag: [String] = []
    private var firstError = ""
    private var bondRetries = 0
    private var fwText: [UInt8] = []
    private var retryItem: DispatchWorkItem?
    private lazy var diagURL: URL = rawDir.appendingPathComponent("zz-diagnostics.txt")
    private func note(_ t: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date())) \(t)"
        diag.append(line); if diag.count > 80 { diag.removeFirst() }
        try? diag.joined(separator: "\n").write(to: diagURL, atomically: true, encoding: .utf8)
    }
    private func fail(_ what: String, _ e: Error?) {
        guard let e else { return }
        let ns = e as NSError
        note("ERROR \(what): \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        if firstError.isEmpty { firstError = "\(what): \(ns.localizedDescription) (code \(ns.code))" }
        if ns.domain == CBATTErrorDomain && (ns.code == 5 || ns.code == 15) { scheduleBondRetry() }
        publish()
    }

    /// WHOOP 5.0 / MG only answers a securely paired phone. Keep retrying so the pairing can finish
    /// once the strap is in pairing mode and the iPhone's pairing request is accepted.
    private func scheduleBondRetry() {
        retryItem?.cancel()
        guard bondRetries < 60, let p = peripheral else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, let p = self.peripheral, p.state == .connected else { return }
            self.bondRetries += 1
            self.note("retry \(self.bondRetries): asking the strap again")
            self.firstError = ""; self.cmdChar = nil
            p.discoverServices(nil)
        }
        retryItem = item
        say("Waiting for secure pairing. Tap the strap until its lights flash blue, and accept the iPhone pairing request.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
    }
    private var watchdog: Timer?
    private var periodic: Timer?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var syncCompletions: [() -> Void] = []
    private(set) var state: State = .off { didSet { publish() } }
    private var message = ""
    private var battery: Int?
    private var liveOn = false
    let store = DayStore()
    private var rawFile: FileHandle?
    private lazy var rawDir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("raw", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func openRaw() {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let url = rawDir.appendingPathComponent("raw-\(f.string(from: Date()))-\(gen.rawValue).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        rawFile = try? FileHandle(forWritingTo: url)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: rawDir.path)) ?? []).sorted()
        for old in files.filter({ $0.hasPrefix("raw-") }).dropLast(60) { try? FileManager.default.removeItem(at: rawDir.appendingPathComponent(old)) }
    }

    func rawFiles() -> [URL] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: rawDir, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        let cutoff = Date().addingTimeInterval(-36 * 3600)
        let logs = files.filter { f in
            guard f.lastPathComponent.hasPrefix("raw-") else { return false }
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return m > cutoff
        }.suffix(6)
        return Array(logs) + files.filter { $0.lastPathComponent.hasPrefix("zz-") }
    }

    private func logRaw(_ b: [UInt8]) {
        guard let h = rawFile else { return }
        let line = String(format: "%.3f ", Date().timeIntervalSince1970) + b.map { String(format: "%02x", $0) }.joined() + "\n"
        if let d = line.data(using: .utf8) { h.write(d) }
    }

    private let defaults = UserDefaults.standard
    private var savedID: UUID? {
        get { defaults.string(forKey: "strapID").flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: "strapID") }
    }
    var lastSync: Date? {
        get { defaults.object(forKey: "lastSync") as? Date }
        set { defaults.set(newValue, forKey: "lastSync") }
    }
    private var rewind: UInt32 { UInt32(max(0, defaults.integer(forKey: "rewindPages"))) }

    private var services: [CBUUID] { [CBUUID(string: WhoopProtocol.g4Service), CBUUID(string: WhoopProtocol.g5Service)] }

    func start() {
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "pulse.central",
                                             CBCentralManagerOptionShowPowerAlertKey: true])
        periodic = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in self?.syncNow(manual: false) }
    }

    func status() -> [String: Any] {
        var s: [String: Any] = ["state": state.rawValue, "message": message, "gen": gen == .g4 ? "WHOOP 4.0" : "WHOOP 5.0 / MG",
                                "name": peripheral?.name ?? "", "bursts": bursts, "badCRC": badCRC,
                                "readings": store.readingsThisSync, "live": liveOn,
                                "kinds": kinds.map { "\($0.key):\($0.value)" }.joined(separator: " "), "firstError": firstError, "alarmAt": defaults.double(forKey: "confirmedAlarm") * 1000, "smart": smart.status(), "diag": diag.suffix(8).joined(separator: "\n")]
        if let b = battery { s["battery"] = b }
        if let l = lastSync { s["lastSync"] = l.timeIntervalSince1970 * 1000 }
        return s
    }

    private func publish() { onStatus?(status()) }
    private func say(_ m: String) { message = m; publish(); NSLog("PULSE strap: %@", m) }

    // MARK: connection

    func forgetAndScan() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil; savedID = nil
        connectBest()
    }

    private func connectBest() {
        guard central.state == .poweredOn else { return }
        if let id = savedID, let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(p); return
        }
        if let p = central.retrieveConnectedPeripherals(withServices: services).first {
            connect(p); return
        }
        state = .scanning
        say("Looking for your strap. Keep it close and make sure no other app is using it.")
        central.scanForPeripherals(withServices: services, options: nil)
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p; p.delegate = self
        state = .connecting; say("Connecting to \(p.name ?? "strap")…")
        central.connect(p, options: nil)
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            if let p = peripheral {
                if p.state == .connected { p.delegate = self; p.discoverServices(nil) } else { connect(p) }
            } else { connectBest() }
        case .unauthorized: state = .off; say("Bluetooth permission is off. Allow it for PULSE in iPhone Settings.")
        case .poweredOff: state = .off; say("Bluetooth is off.")
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
            peripheral = p; p.delegate = self
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        c.stopScan(); connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        savedID = p.identifier
        note("connected to \(p.name ?? "?")")
        bondRetries = 0
        state = .connected; say("Connected. Setting up…")
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        say("Could not connect: \(error?.localizedDescription ?? "unknown"). Retrying…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.central.connect(p, options: nil) }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        note("disconnected" + (error.map { ": \(($0 as NSError).localizedDescription)" } ?? ""))
        cmdChar = nil; buf = []
        if syncState != "idle" { finishSync("strap disconnected") }
        state = .connecting; say("Strap out of range. Reconnecting automatically…")
        c.connect(p, options: nil) // stays pending until the strap is back, also in the background
    }

    // MARK: discovery

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] {
            let id = s.uuid.uuidString.lowercased()
            if id == WhoopProtocol.g4Service { gen = .g4; p.discoverCharacteristics(nil, for: s) }
            else if id == WhoopProtocol.g5Service { gen = .g5; p.discoverCharacteristics(nil, for: s) }
            else if s.uuid == CBUUID(string: "180F") || s.uuid == CBUUID(string: "180D") { p.discoverCharacteristics(nil, for: s) }
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let sid = s.uuid.uuidString.lowercased()
        if s.uuid == CBUUID(string: "180F") {
            for c in s.characteristics ?? [] where c.uuid == CBUUID(string: "2A19") { p.readValue(for: c); p.setNotifyValue(true, for: c) }
            return
        }
        if s.uuid == CBUUID(string: "180D") {
            for c in s.characteristics ?? [] where c.uuid == CBUUID(string: "2A37") { p.setNotifyValue(true, for: c) }
            return
        }
        guard sid == WhoopProtocol.g4Service || sid == WhoopProtocol.g5Service else { return }
        notifyPending = 0
        note("service \(sid) chars: " + (s.characteristics ?? []).map { "\($0.uuid.uuidString.prefix(8).lowercased()) props=\($0.properties.rawValue)" }.joined(separator: ", "))
        for c in s.characteristics ?? [] {
            let u = c.uuid.uuidString.lowercased()
            if u == WhoopProtocol.charUUID(gen, 2) { cmdChar = c }
            if [3, 4, 5, 7].map({ WhoopProtocol.charUUID(gen, $0) }).contains(u) {
                notifyPending += 1; p.setNotifyValue(true, for: c)
            }
        }
        if notifyPending == 0 { afterNotify() }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        note("notify \(c.uuid.uuidString.prefix(8).lowercased()) -> " + (error == nil ? "ok" : "failed"))
        fail("subscribe \(c.uuid.uuidString.prefix(8).lowercased())", error)
        guard c.service?.uuid.uuidString.lowercased() == WhoopProtocol.charUUID(gen, 1) else { return }
        notifyPending -= 1
        if notifyPending == 0 { afterNotify() }
    }

    private func afterNotify() {
        if let r = retryItem, !r.isCancelled, !firstError.isEmpty { return }
        if firstError.isEmpty { bondRetries = 0; retryItem?.cancel(); retryItem = nil }
        write(WhoopProtocol.hello(gen))
        state = .idle
        say("Ready.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.resendAlarm()
            if self.liveOn { self.enableLive() }
            if (self.lastSync.map { Date().timeIntervalSince($0) > 10 * 60 } ?? true) { self.syncNow(manual: false) }
        }
    }

    // MARK: writing

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        note("write \(c.uuid.uuidString.prefix(8).lowercased()) -> " + (error == nil ? "ok" : "failed"))
        fail("write", error)
    }

    private func write(_ bytes: [UInt8]) {
        guard let p = peripheral, let c = cmdChar else { return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        note("sending \(bytes.count) bytes \(type == .withResponse ? "with" : "without") response, first bytes " + bytes.prefix(6).map { String(format: "%02x", $0) }.joined())
        p.writeValue(Data(bytes), for: c, type: type)
    }

    private func cmd(_ cmd: UInt8, _ data: [UInt8] = []) {
        seq = seq &+ 1
        write(WhoopProtocol.command(gen, seq: seq, cmd: cmd, data: data))
    }

    // MARK: history sync

    /// Pull new history when the last sync is older than `minutes`. Called on app open and whenever the strap wakes the app.
    func syncIfDue(minutes: Double = 15) {
        guard syncState == "idle", peripheral?.state == .connected, cmdChar != nil else { return }
        if (lastSync.map { Date().timeIntervalSince($0) > minutes * 60 } ?? true) { syncNow(manual: false) }
    }

    func syncNow(manual: Bool, completion: (() -> Void)? = nil) {
        if let completion { syncCompletions.append(completion) }
        guard let current = peripheral, current.state == .connected, cmdChar != nil else {
            if manual { say(peripheral == nil ? "No strap paired yet." : "Waiting for the strap to connect…") }
            if peripheral == nil || p_disconnected() { connectBest() }
            runCompletions(); return
        }
        guard syncState == "idle" else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "pulse-sync") { [weak self] in self?.finishSync("iOS paused the sync") }
        syncState = "range"; bursts = 0; badCRC = 0; kinds = [:]; page = 0
        store.resetSyncCounter()
        firstError = ""
        openRaw()
        state = .syncing; say("Syncing history…")
        lastRx = Date(); lastHist = Date(); syncStart = Date(); rxBytes = 0
        cmd(WhoopProtocol.cmdGetDataRange, gen == .g4 ? [0] : [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.syncState == "range" { self?.startTransfer() }
        }
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastHist) > 25 { self.finishSync(self.bursts == 0 ? "strap sent no history" : "no more data from the strap") }
            else if Date().timeIntervalSince(self.syncStart) > 600 { self.finishSync("time limit") }
        }
    }

    private func p_disconnected() -> Bool { peripheral?.state != .connected }

    private func startTransfer() {
        guard syncState == "range" else { return }
        syncState = "transfer"
        cmd(WhoopProtocol.cmdSendHistory, gen == .g4 ? [0] : [])
    }

    private func finishSync(_ why: String) {
        guard syncState != "idle" else { return }
        syncState = "idle"
        watchdog?.invalidate(); watchdog = nil
        try? rawFile?.close(); rawFile = nil
        let n = store.readingsThisSync
        let changed = store.flush()
        lastSync = Date()
        state = .idle
        say(n > 0 ? "Synced \(n) readings (\(why))." : "\(firstError.isEmpty ? "" : "Strap refused: " + firstError + ". ")No new readings: \(why). Received \(rxBytes) bytes, \(bursts) blocks, types \(kinds.isEmpty ? "none" : kinds.map { "\($0.key)" }.joined(separator: ",")).")
        NSLog("PULSE sync done: %@ bursts=%ld badCRC=%ld kinds=%@", why, bursts, badCRC, kinds.description)
        if !changed.isEmpty { onDaysChanged?(changed) }
        saveFirmwareLog()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.flushQueued(); self?.smart.save(); self?.smartCheck() }
        runCompletions()
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
    }

    private func runCompletions() {
        let c = syncCompletions; syncCompletions = []
        c.forEach { $0() }
    }

    private func onPayload(_ p: [UInt8], ok: Bool) {
        if !ok { badCRC += 1 }
        guard let t = p.first else { return }
        if [0x24, 0x2f, 0x31, 0x38].contains(t) { lastHist = Date() }
        switch t {
        case 0x24 where p.count >= 5:
            let c = p[2], res = p[4]
            if c == 67 && res == 1 && p.count >= 11 && p[5] == 4 {
                let t = Double(WhoopProtocol.u32(p, 7))
                defaults.set(t > Date().timeIntervalSince1970 ? t : 0, forKey: "confirmedAlarm"); publish()
            }
            if c == 69 && res == 1 { defaults.set(0, forKey: "confirmedAlarm"); publish() }
            if ![WhoopProtocol.cmdGetDataRange, WhoopProtocol.cmdSendHistory, WhoopProtocol.cmdHistoryResult].contains(c) {
                note("strap answered command \(c): " + p.prefix(20).map { String(format: "%02x", $0) }.joined())
            }
            if c == WhoopProtocol.cmdGetDataRange && syncState == "range" {
                if gen == .g4 && p.count >= 14 {
                    let last = WhoopProtocol.u32(p, 10)
                    page = last >= rewind ? last &+ 1 &- rewind : 0
                }
                if res == 2 && gen == .g5 { return }
                startTransfer()
            } else if c == WhoopProtocol.cmdSendHistory && syncState == "transfer" && gen == .g4 {
                cmd(WhoopProtocol.cmdHistoryResult, WhoopProtocol.pagePayload(page))
            }
        case 0x2f:
            kinds[p[1], default: 0] += 1
            if kinds[p[1]] == 1 { note("record kind \(p[1]) (\(p.count) bytes): " + p.prefix(80).map { String(format: "%02x", $0) }.joined()) }
            if let r = WhoopProtocol.decodeRecord(p, gen: gen) { store.add(r); smart.feed(r) }
            if store.readingsThisSync % 600 == 0 && store.readingsThisSync > 0 { say("Syncing… \(store.readingsThisSync) readings") }
        case 0x32 where p.count > 13:
            fwText.append(contentsOf: p[13...].filter { $0 != 0 })
            if fwText.count > 40000 { fwText.removeFirst(fwText.count - 40000) }
        case 0x31, 0x38:
            guard p.count >= 3 else { return }
            let kind = t == 0x38 && p.count >= 4 ? WhoopProtocol.u16(p, 2) : Int(p[2])
            if kind == 2 {
                bursts += 1
                if bursts > 6000 { finishSync("safety stop"); return }
                if gen == .g4 { page &+= 1; cmd(WhoopProtocol.cmdHistoryResult, WhoopProtocol.pagePayload(page)) }
                else if p.count >= 21 { cmd(WhoopProtocol.cmdHistoryResult, [UInt8(1)] + Array(p[13..<21])) }
            } else if kind == 3 {
                finishSync("strap says all history sent")
            }
        default:
            break
        }
    }

    // MARK: wrist alarm (strap vibrates at the set time)

    /// Command 0x42 carries [1, unix time (4 bytes LE), 4 zero bytes]. The strap holds one alarm.
    private var queued: [(UInt8, [UInt8], String)] = []

    /// Commands that must not interleave with a history download wait until it ends.
    private func send(_ c: UInt8, _ data: [UInt8], _ label: String) {
        guard cmdChar != nil, peripheral?.state == .connected else { note("\(label): strap not connected, kept for later"); queued.append((c, data, label)); return }
        // Haptics and alarm commands go straight away, even during a history download (verified safe on WHOOP 5).
        let immediate: Set<UInt8> = [19, 66, 67, 68, 69, 122]
        if syncState != "idle" && !immediate.contains(c) { note("\(label): waiting for the sync to finish"); queued.append((c, data, label)); return }
        note("\(label): sending command \(c)")
        cmd(c, data)
    }

    private func flushQueued() {
        let q = queued; queued = []
        for (i, x) in q.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 * Double(i)) { [weak self] in self?.send(x.0, x.1, x.2) }
        }
    }

    // WHOOP 5.0 haptics. Effect bytes are haptic-driver waveforms; 47 = strong buzz, 0x98 = 240 ms pause.
    static let buzzFx: [UInt8] = [47, 0x98, 47, 0x98, 47, 0x98, 47, 0x98]

    /// Alarm SET (66), revision 4: [4, id, unix u32, ticks u16, 8 effects, loop u16, repeat, duration s, crescendo].
    private var testAlarmUntil = Date.distantPast
    let smart = SmartWake()
    private var lastSmartCheck = Date.distantPast

    func setAlarm(unix: UInt32, test: Bool = false) {
        if test { testAlarmUntil = Date(timeIntervalSince1970: Double(unix) + 90) }
        else {
            defaults.set(Double(unix), forKey: "pendingAlarm")
            // never overwrite a test alarm that has not rung yet; send the daily alarm right after it
            if Date() < testAlarmUntil {
                note("daily alarm kept until the test alarm has rung")
                DispatchQueue.main.asyncAfter(deadline: .now() + testAlarmUntil.timeIntervalSinceNow + 2) { [weak self] in self?.resendAlarm() }
                return
            }
        }
        queued.removeAll { $0.0 == 66 || $0.0 == 4 }
        if gen == .g5 {
            let body: [UInt8] = [4, 1] + WhoopProtocol.le32(unix) + [0, 0] + StrapManager.buzzFx + [0, 0, 7, 60, 0]
            send(66, body, "alarm at \(unix) (in \(Int(Double(unix) - Date().timeIntervalSince1970)) s)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.send(67, [4, 1], "read alarm back") }
        } else {
            send(66, [1] + WhoopProtocol.le32(unix) + [0, 0, 0, 0], "alarm (4.0) at \(unix)")
        }
    }

    func buzzTest(_ kind: String) {
        switch kind {
        case "a": send(19, [1, 47, 0x98, 0, 0, 0, 0, 0, 0, 0, 0, 0], "buzz now")
        case "b": setAlarm(unix: UInt32(Date().timeIntervalSince1970 + 120), test: true)
        case "c": send(67, [4, 1], "read alarm")
        case "d": send(68, [2, 1], "ring alarm 1 now")
        case "e": send(19, [1] + StrapManager.buzzFx + [0, 0, 2], "long buzz")
        case "stop": send(69, [2, 255], "disable alarms"); send(122, [1], "stop haptics")
        default: send(11, [], "read strap clock")
        }
    }

    private func saveFirmwareLog() {
        guard !fwText.isEmpty else { return }
        try? Data(fwText).write(to: rawDir.appendingPathComponent("zz-firmware.txt"))
    }

    /// Re-decode every saved raw log (keeps last night even if it was decoded wrongly before).
    func rebuildFromRaw() {
        guard syncState == "idle" else { say("Wait for the sync to finish, then try again."); return }
        say("Rebuilding from saved strap logs…")
        let dir = rawDir, st = store
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("raw-") }.sorted()
            var n = 0
            st.resetSyncCounter()
            for name in files {
                let g: Gen = name.contains("-g5") ? .g5 : .g4
                guard let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { continue }
                var buf: [UInt8] = []
                for line in text.split(separator: "\n") {
                    guard let sp = line.firstIndex(of: " ") else { continue }
                    let hex = line[line.index(after: sp)...]
                    var b: [UInt8] = []; b.reserveCapacity(hex.count / 2)
                    var it = hex.utf8.makeIterator()
                    while let h = it.next(), let l = it.next() {
                        let hv: UInt8 = h >= 97 ? h &- 87 : h >= 65 ? h &- 55 : h &- 48
                        let lv: UInt8 = l >= 97 ? l &- 87 : l >= 65 ? l &- 55 : l &- 48
                        b.append((hv << 4) | (lv & 0x0f))
                    }
                    if b.first == 0x10 && buf.isEmpty && b.count >= 4 { continue }
                    let (frames, rest) = WhoopProtocol.splitFrames(g, buf + b)
                    buf = rest.count > 8192 ? [] : rest
                    for f in frames where f.payload.first == 0x2f {
                        if let r = WhoopProtocol.decodeRecord(f.payload, gen: g) { st.add(r); n += 1 }
                    }
                }
            }
            DispatchQueue.main.async {
                let changed = st.flush(replace: true)
                self?.note("rebuilt \(n) readings from \(files.count) logs, days \(changed.joined(separator: " "))")
                self?.say("Rebuilt \(n) readings from \(files.count) saved logs.")
                if !changed.isEmpty { self?.onDaysChanged?(changed) }
            }
        }
    }

    private func resendAlarm() {
        let next = smart.latest
        let t = next > 0 ? next : defaults.double(forKey: "pendingAlarm")
        if t > Date().timeIntervalSince1970 + 5 { setAlarm(unix: UInt32(t)) }
    }

    /// Smart wake: inside the window, keep data fresh and move the alarm to now when you surface.
    func smartCheck() {
        guard smart.inWindow() else { return }
        let now = Date().timeIntervalSince1970
        if let reason = smart.decide(now: now) {
            note("smart wake: \(reason)")
            let t = UInt32(now + 12)
            send(66, [4, 1] + WhoopProtocol.le32(t) + [0, 0] + StrapManager.buzzFx + [0, 0, 7, 60, 0], "smart wake alarm now")
            smart.markFired(reason: reason, at: now)
            defaults.set(0, forKey: "pendingAlarm")
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in self?.resendAlarm() }   // next day's alarm afterwards
            publish(); return
        }
        if syncState == "idle", (lastSync.map { Date().timeIntervalSince($0) > 100 } ?? true) { syncNow(manual: false) }
    }

    // MARK: live heart rate

    func setLive(_ on: Bool) {
        liveOn = on
        if on { enableLive() }
        publish()
    }

    private func enableLive() {
        guard cmdChar != nil else { return }
        if gen == .g4 {
            cmd(WhoopProtocol.cmdHRBroadcast, [1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.peripheral?.discoverServices([CBUUID(string: "180D")]) }
        } else {
            cmd(WhoopProtocol.cmdEnableOptical, [1, 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.cmd(WhoopProtocol.cmdToggleOptical, [1, 1]) }
        }
    }

    // MARK: notifications

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard let data = c.value else { return }
        let b = [UInt8](data)
        if c.uuid == CBUUID(string: "2A19"), let v = b.first { battery = Int(v); publish(); return }
        if c.uuid == CBUUID(string: "2A37"), b.count >= 2 {
            let flags = b[0]; var i = 1
            let bpm = flags & 1 != 0 && b.count >= 3 ? WhoopProtocol.u16(b, 1) : Int(b[1])
            i += flags & 1 != 0 ? 2 : 1
            if flags & 8 != 0 { i += 2 }
            var rr: [Int] = []
            if flags & 16 != 0 { while i + 1 < b.count { rr.append(Int(Double(WhoopProtocol.u16(b, i)) / 1024 * 1000)); i += 2 } }
            if liveOn { onLive?(bpm, rr) }
            return
        }
        lastRx = Date()
        if lastRx.timeIntervalSince(lastWake) > 60 { lastWake = lastRx; onWake?(); DispatchQueue.main.async { [weak self] in self?.syncIfDue() } }
        if smart.inWindow() && lastRx.timeIntervalSince(lastSmartCheck) > 30 { lastSmartCheck = lastRx; DispatchQueue.main.async { [weak self] in self?.smartCheck() } }
        rxBytes += b.count
        logRaw(b)
        if b.first == 0x10 && buf.isEmpty && b.count >= 4 {
            let bpm = Int((Double(WhoopProtocol.u16(b, 2)) / 10).rounded())
            if liveOn && bpm > 25 && bpm < 230 { onLive?(bpm, []) }
            return
        }
        let (frames, rest) = WhoopProtocol.splitFrames(gen, buf + b)
        buf = rest.count > 8192 ? [] : rest
        for f in frames { onPayload(f.payload, ok: f.ok) }
    }
}
