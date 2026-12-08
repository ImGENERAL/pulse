import Foundation

/// Reads glucose files that an iPhone Shortcut saves into Files > On My iPhone > PULSE > Glucose.
/// Works without the HealthKit permission. Each line: date, value (ISO date, epoch, or common formats; mg/dL or mmol/L).
final class GlucoseInbox {
    private let d = UserDefaults.standard
    private let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Glucose", isDirectory: true)
    private(set) var lastNote = ""

    var total: Int { d.integer(forKey: "inboxTotal") }
    var newest: Double { d.double(forKey: "inboxNewest") }

    func status() -> [String: Any] { ["total": total, "newest": newest, "note": lastNote] }

    func ensureFolder() { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

    /// Returns new rows [[ms, mg/dL]] from files changed since the last scan.
    func scan() -> [[Double]] {
        ensureFolder()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var out: [[Double]] = []
        var stamps = (d.dictionary(forKey: "inboxStamps") as? [String: Double]) ?? [:]
        for f in files where ["txt", "csv", "json"].contains(f.pathExtension.lowercased()) {
            let m = ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast).timeIntervalSince1970
            if let old = stamps[f.lastPathComponent], old >= m { continue }
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let rows = parse(text)
            stamps[f.lastPathComponent] = m
            if rows.isEmpty { lastNote = "\(f.lastPathComponent): no readings found"; continue }
            out.append(contentsOf: rows)
        }
        d.set(stamps, forKey: "inboxStamps")
        if !out.isEmpty {
            d.set(total + out.count, forKey: "inboxTotal")
            d.set(max(newest, out.map { $0[0] }.max() ?? 0), forKey: "inboxNewest")
            lastNote = ""
        }
        return out
    }

    private static let fmts: [String] = [
        "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
        "dd/MM/yyyy HH:mm:ss", "dd/MM/yyyy HH:mm", "MM/dd/yyyy HH:mm", "d MMM yyyy 'at' HH:mm", "d MMM yyyy 'at' h:mm a",
        "MMM d, yyyy 'at' h:mm a", "MMM d, yyyy, h:mm a", "d MMM yyyy, HH:mm", "d MMM yyyy HH:mm:ss"
    ]

    private func date(_ s0: String) -> Double? {
        let s = s0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t"))
        if let n = Double(s) { return n > 1e11 ? n : (n > 1e8 ? n * 1000 : nil) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let dt = iso.date(from: s) { return dt.timeIntervalSince1970 * 1000 }
        iso.formatOptions = [.withInternetDateTime]
        if let dt = iso.date(from: s) { return dt.timeIntervalSince1970 * 1000 }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        for p in GlucoseInbox.fmts { f.dateFormat = p; if let dt = f.date(from: s) { return dt.timeIntervalSince1970 * 1000 } }
        return nil
    }

    private func parse(_ text: String) -> [[Double]] {
        var rows: [[Double]] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let raw = String(line)
            let parts = raw.split(whereSeparator: { ",;\t".contains($0) }).map(String.init)
            guard parts.count >= 2, let t = date(parts[0]) else { continue }
            let vs = parts[1...].joined(separator: " ")
            guard let r = vs.range(of: "[0-9]+([.,][0-9]+)?", options: .regularExpression),
                  var v = Double(vs[r].replacingOccurrences(of: ",", with: ".")) else { continue }
            if vs.lowercased().contains("mmol") || v < 30 { v *= 18.0182 }
            if v >= 20 && v <= 700 { rows.append([t, (v * 10).rounded() / 10]) }
        }
        return rows
    }
}
