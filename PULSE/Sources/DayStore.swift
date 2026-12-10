import Foundation

/// Per-minute day arrays saved as Documents/strap/YYYY-MM-DD.json:
/// hr (bpm), rm (RMSSD ms from beat intervals), tp (skin °C), mv (movement).
final class DayStore {
    struct Acc {
        var hs = [Double](repeating: 0, count: 1440), hn = [Int](repeating: 0, count: 1440)
        var rr = [[Int]](repeating: [], count: 1440)
        var ts = [Double](repeating: 0, count: 1440), tn = [Int](repeating: 0, count: 1440)
        var ms = [Double](repeating: 0, count: 1440), mn = [Int](repeating: 0, count: 1440)
        var st = [Double](repeating: 0, count: 1440)
        var ac = [Double](repeating: 0, count: 1440), an = [Int](repeating: 0, count: 1440)
        var bs = [Double](repeating: 0, count: 1440), bn = [Int](repeating: 0, count: 1440)
        var dm = [Double](repeating: 0, count: 1440), dn = [Int](repeating: 0, count: 1440)
    }
    static let fields = ["hr", "rm", "tp", "mv", "st", "ac", "bs", "dm"]
    private var prevSteps = -1
    private var prevStepTs: UInt32 = 0

    private var acc: [String: Acc] = [:]
    private var prevG: (Float, Float, Float)?
    private var prevTs: UInt32 = 0
    private(set) var readingsThisSync = 0
    let dir: URL
    private let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()

    init() {
        dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("strap", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func add(_ r: StrapRecord) {
        let date = Date(timeIntervalSince1970: TimeInterval(r.ts))
        let key = fmt.string(from: date)
        let cal = Calendar.current
        let m = min(1439, cal.component(.hour, from: date) * 60 + cal.component(.minute, from: date))
        var a = acc[key] ?? Acc()
        if let h = r.hr { a.hs[m] += Double(h); a.hn[m] += 1 }
        if !r.rr.isEmpty { a.rr[m].append(contentsOf: r.rr) }
        if let t = r.temp { a.ts[m] += t; a.tn[m] += 1 }
        if let g = r.gravity {
            if let p = prevG, r.ts > prevTs, r.ts - prevTs <= 10 {
                let dx = g.0 - p.0, dy = g.1 - p.1, dz = g.2 - p.2
                a.ms[m] += Double((dx * dx + dy * dy + dz * dz).squareRoot()); a.mn[m] += 1
            }
            prevG = g; prevTs = r.ts
        }
        if let sc = r.steps {
            if prevSteps >= 0, r.ts > prevStepTs, r.ts - prevStepTs <= 30 {
                var dlt = sc - prevSteps
                if dlt < 0 && prevSteps > 60000 { dlt += 65536 }
                if dlt > 0 && dlt < 60 { a.st[m] += Double(dlt) }
            }
            prevSteps = sc; prevStepTs = r.ts
        }
        if let x = r.act { a.ac[m] += Double(x); a.an[m] += 1 }
        if let b = r.band { a.bs[m] += b == 2 ? 1 : 0; a.bn[m] += 1 }
        if let y = r.dyn { a.dm[m] += Double(y); a.dn[m] += 1 }
        acc[key] = a
        readingsThisSync += 1
    }

    static func rmssd(_ rr: [Int]) -> Double? {
        let v = rr.filter { $0 > 300 && $0 < 2000 }
        guard v.count >= 5 else { return nil }
        var s = 0.0, n = 0
        for i in 1..<v.count {
            let d = Double(v[i] - v[i - 1])
            if abs(d) < 200 { s += d * d; n += 1 }
        }
        return n > 0 ? (s / Double(n)).squareRoot() : nil
    }

    /// Write accumulated minutes into day files (merging with what is already there). Returns changed day keys.
    @discardableResult
    func flush(replace: Bool = false) -> [String] {
        var changed: [String] = []
        for (key, a) in acc {
            var day = (replace ? nil : load(key)) ?? [:]
            for k in DayStore.fields where (day[k]?.count ?? 0) != 1440 { day[k] = [Double](repeating: 0, count: 1440) }
            for i in 0..<1440 {
                if a.hn[i] > 0 { day["hr"]![i] = (a.hs[i] / Double(a.hn[i])).rounded() }
                if let x = DayStore.rmssd(a.rr[i]) { day["rm"]![i] = x.rounded() }
                if a.tn[i] > 0 { day["tp"]![i] = ((a.ts[i] / Double(a.tn[i])) * 100).rounded() / 100 }
                if a.mn[i] > 0 { day["mv"]![i] = ((a.ms[i] / Double(a.mn[i])) * 10000).rounded() / 10000 }
                if a.st[i] > 0 { day["st"]![i] = a.st[i] }
                if a.an[i] > 0 { day["ac"]![i] = ((a.ac[i] / Double(a.an[i])) * 100).rounded() / 100 }
                if a.bn[i] > 0 { day["bs"]![i] = ((a.bs[i] / Double(a.bn[i])) * 100).rounded() / 100 }
                if a.dn[i] > 0 { day["dm"]![i] = ((a.dm[i] / Double(a.dn[i])) * 10000).rounded() / 10000 }
            }
            if let data = try? JSONSerialization.data(withJSONObject: day) {
                try? data.write(to: dir.appendingPathComponent("\(key).json"), options: .atomic)
                changed.append(key)
            }
        }
        acc.removeAll()
        return changed.sorted()
    }

    func resetSyncCounter() { readingsThisSync = 0 }

    func load(_ key: String) -> [String: [Double]]? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("\(key).json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [Double]] else { return nil }
        return obj
    }

    func allKeys() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }
}
