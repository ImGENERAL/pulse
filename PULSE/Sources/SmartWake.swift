import Foundation
import UserNotifications

/// Smart wake-up. The strap always holds an alarm at the latest wake time (safety net).
/// Inside the wake window PULSE watches the newest strap records and moves the alarm to "now"
/// when you surface: the strap's own sleep flag leaves SLEEP, or movement and heart rate rise together.
/// Modes: exact, smart (window before latest), cycle (end of a 90-min cycle near latest), goal (sleep need met).
final class SmartWake {
    struct Rec { let ts: Double; let hr: Int?; let band: Int?; let dyn: Float? }
    private let d = UserDefaults.standard
    private var recent: [Rec] = []
    private var sleepMinutes = Set<Int>()   // minute numbers (unix/60) with the SLEEP flag tonight
    private var night = ""                  // date key of the night being tracked

    init() {
        night = d.string(forKey: "swNight") ?? ""
        sleepMinutes = Set((d.array(forKey: "swSleep") as? [Int]) ?? [])
    }
    /// Keep tonight's sleep minutes across app restarts.
    func save() { d.set(night, forKey: "swNight"); d.set(Array(sleepMinutes), forKey: "swSleep") }

    var cfg: [String: Any] { d.dictionary(forKey: "smartWake") ?? [:] }
    var mode: String { cfg["mode"] as? String ?? "exact" }
    /// Next wake time that has not passed or been used (unix seconds), from the 7-day queue the app sends.
    var latest: Double {
        let now = Date().timeIntervalSince1970
        let used = Set((d.array(forKey: "alarmUsed") as? [Double]) ?? [])
        let q = ((d.array(forKey: "alarmQueue") as? [Double]) ?? []).sorted()
        return q.first { $0 > now - 60 && !used.contains($0) } ?? 0
    }
    func setQueue(_ q: [Double]) { d.set(q, forKey: "alarmQueue") }
    func markUsed(_ t: Double) { var u = (d.array(forKey: "alarmUsed") as? [Double]) ?? []; u.append(t); d.set(Array(u.suffix(20)), forKey: "alarmUsed") }
    var window: Double { ((cfg["window"] as? NSNumber)?.doubleValue ?? 30) * 60 }
    var need: Double { ((cfg["need"] as? NSNumber)?.doubleValue ?? 480) * 60 }

    func configure(_ c: [String: Any]) {
        d.set(c, forKey: "smartWake")
    }

    private func nightKey(_ t: Double) -> String {
        // nights run 15:00 → 15:00 so one sleep never splits
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: t - 15 * 3600))
    }

    func feed(_ r: StrapRecord) {
        let t = Double(r.ts)
        guard t > Date().timeIntervalSince1970 - 6 * 3600 else { return }
        let k = nightKey(t)
        if k != night { night = k; sleepMinutes = []; recent = [] }
        recent.append(Rec(ts: t, hr: r.hr, band: r.band, dyn: r.dyn))
        if recent.count > 2400 { recent.removeFirst(recent.count - 2400) }
        if r.band == 2 { sleepMinutes.insert(Int(t / 60)) }
    }

    var onset: Double? { sleepMinutes.min().map { Double($0) * 60 } }
    var asleep: Double { Double(sleepMinutes.count) * 60 }

    /// Where the window starts for the current mode (unix seconds), nil if no smart window.
    func windowStart() -> Double? {
        guard latest > 0, mode != "exact" else { return nil }
        switch mode {
        case "cycle":
            if let t = cycleTarget() { return t - 15 * 60 }   // last cycle end is always within 90 min of the wake time
            return latest - window
        case "goal": return latest - max(window, 30 * 60)
        default: return latest - window
        }
    }

    /// End of the last full 90-minute cycle that finishes before the latest wake time.
    func cycleTarget() -> Double? {
        guard let on = onset else { return nil }
        let n = floor((latest - on) / 5400)
        guard n >= 3 else { return nil }
        return on + n * 5400
    }

    func inWindow(_ now: Double = Date().timeIntervalSince1970) -> Bool {
        guard let s = windowStart() else { return false }
        return now >= s && now < latest - 60 && d.string(forKey: "smartFired") != night
    }

    /// Signs that you are surfacing, using the last few minutes of records.
    func lightSign(now: Double) -> String? {
        let last3 = recent.filter { $0.ts >= now - 4 * 60 }
        guard last3.count >= 8 else { return nil }
        let bands = last3.compactMap { $0.band }
        if bands.count >= 8 && Double(bands.filter { $0 != 2 }.count) / Double(bands.count) >= 0.6 { return "your strap sees you leaving deep rest" }
        let base = recent.filter { $0.ts >= now - 35 * 60 && $0.ts < now - 4 * 60 }
        let hrB = base.compactMap { $0.hr }.sorted(), dyB = base.compactMap { $0.dyn }.sorted()
        let hrN = last3.compactMap { $0.hr }, dyN = last3.compactMap { $0.dyn }
        guard hrB.count >= 30, !hrN.isEmpty else { return nil }
        let hrMed = Double(hrB[hrB.count / 2]), hrNow = Double(hrN.reduce(0, +)) / Double(hrN.count)
        let dyMed = dyB.isEmpty ? 0 : Double(dyB[dyB.count / 2]), dyNow = dyN.isEmpty ? 0 : Double(dyN.reduce(0, +)) / Double(dyN.count)
        if hrNow >= hrMed + 6 && dyNow > max(0.02, dyMed * 2.5) { return "you moved and your heart rate rose (light sleep)" }
        if hrNow >= hrMed + 9 { return "your heart rate rose (light or REM sleep ending)" }
        return nil
    }

    /// Returns a reason when the alarm should fire now.
    func decide(now: Double = Date().timeIntervalSince1970) -> String? {
        guard inWindow(now) else { return nil }
        let sign = lightSign(now: now)
        switch mode {
        case "cycle":
            if let t = cycleTarget() {
                if now >= t - 15 * 60, let s = sign { return "end of a sleep cycle: " + s }
                if now >= t + 10 * 60 { return "your sleep cycle ended" }
                return nil
            }
            return sign
        case "goal":
            guard asleep >= need else { return nil }
            if let s = sign { return "sleep need met and " + s }
            if now >= (onset ?? now) + need + 20 * 60 { return "your sleep need is met" }
            return nil
        default:
            return sign
        }
    }

    func markFired(reason: String, at now: Double) {
        d.set(night, forKey: "smartFired")
        markUsed(latest)
        let h = Int(asleep / 3600), m = Int(asleep.truncatingRemainder(dividingBy: 3600) / 60)
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let n = UNMutableNotificationContent()
        n.title = "Good morning ☀︎"
        n.body = "Woke you at \(f.string(from: Date(timeIntervalSince1970: now))) because \(reason)." + (asleep > 0 ? " About \(h)h \(m)m asleep." : "")
        n.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pulse.wake.\(Int(now))", content: n, trigger: nil))
        var log = d.array(forKey: "wakeLog") as? [[String: Any]] ?? []
        log.append(["t": now * 1000, "reason": reason, "mode": mode, "latest": latest * 1000, "asleep": asleep / 60])
        d.set(Array(log.suffix(30)), forKey: "wakeLog")
    }

    func status() -> [String: Any] {
        ["mode": mode, "latest": latest * 1000, "windowStart": (windowStart() ?? 0) * 1000, "onset": (onset ?? 0) * 1000,
         "asleep": asleep / 60, "cycleTarget": (cycleTarget() ?? 0) * 1000, "log": d.array(forKey: "wakeLog") ?? []]
    }
}
