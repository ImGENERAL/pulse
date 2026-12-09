import SwiftUI
import WidgetKit

// MARK: data

struct WData: Codable {
    var rec: Int?; var sleepMin: Int?; var sp: Int?; var str: Double?; var hrv: Int?; var rhr: Int?
    var bed: String?; var wake: String?; var needMin: Int?; var caf: Int?; var cutoff: Double?
    var glu: Int?; var gluT: Double?; var gunit: String?; var week: [Int]?; var insight: String?; var day: String?; var updated: Double?

    static func load() -> WData? {
        let d = UserDefaults(suiteName: "group.com.pulse.app")
        guard let s = d?.string(forKey: "widget"), let data = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WData.self, from: data)
    }
    static let sample = WData(rec: 82, sleepMin: 411, sp: 75, str: 11.4, hrv: 55, rhr: 60, bed: "23:30", wake: "07:15", needMin: 525, caf: 40,
                              cutoff: nil, glu: 112, gluT: nil, gunit: "mg", week: [61, 30, 68, 56, 48, 62, 82], insight: "Late caffeine lowers your recovery", day: nil, updated: nil)
}

struct Entry: TimelineEntry { let date: Date; let d: WData?; let isSample: Bool }

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), d: .sample, isSample: true) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        let d = WData.load(); completion(Entry(date: Date(), d: d ?? .sample, isSample: d == nil))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let e = Entry(date: Date(), d: WData.load(), isSample: false)
        completion(Timeline(entries: [e], policy: .after(Date().addingTimeInterval(30 * 60))))
    }
}

// MARK: style

enum P {
    static let bg = Color(red: 0.04, green: 0.05, blue: 0.07)
    static let card = Color.white.opacity(0.07)
    static let sleep = Color(red: 0.54, green: 0.56, blue: 1.0)
    static let strain = Color(red: 0.25, green: 0.55, blue: 1.0)
    static let teal = Color(red: 0.2, green: 0.8, blue: 0.75)
    static func rec(_ v: Int?) -> Color {
        guard let v else { return .gray }
        return v >= 67 ? Color(red: 0.13, green: 0.82, blue: 0.47) : v >= 34 ? Color(red: 1.0, green: 0.8, blue: 0.2) : Color(red: 1.0, green: 0.3, blue: 0.3)
    }
}

extension View {
    @ViewBuilder func pulseBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) { self.containerBackground(P.bg, for: .widget) }
        else { self.padding(12).background(P.bg) }
    }
}

struct Ring: View {
    let value: Double; let color: Color; let label: String; let text: String; var size: CGFloat = 54; var line: CGFloat = 6
    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.1), lineWidth: line)
                Circle().trim(from: 0, to: max(0.001, min(1, value))).stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round)).rotationEffect(.degrees(-90))
                Text(text).font(.system(size: size * 0.3, weight: .bold, design: .rounded)).foregroundColor(.white).minimumScaleFactor(0.5).lineLimit(1).padding(line)
            }.frame(width: size, height: size)
            Text(label).font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.6))
        }
    }
}

func hm(_ m: Int?) -> String { guard let m else { return "–" }; return "\(m / 60):" + String(format: "%02d", m % 60) }
func recText(_ v: Int?) -> String { v.map { "\($0)%" } ?? "–" }
func strText(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "–" }
func gluText(_ d: WData) -> String {
    guard let g = d.glu else { return "–" }
    return d.gunit == "mmol" ? String(format: "%.1f", Double(g) / 18.0) : "\(g)"
}

struct EmptyView2: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "waveform.path.ecg").font(.title2).foregroundColor(P.strain)
            Text("Open PULSE").font(.caption.bold()).foregroundColor(.white)
            Text("to load your data").font(.caption2).foregroundColor(.white.opacity(0.6))
        }
    }
}

// MARK: Home screen widget

struct MainView: View {
    @Environment(\.widgetFamily) var family
    let e: Entry
    var body: some View {
        Group {
            if let d = e.d {
                switch family {
                case .systemSmall: small(d)
                case .systemMedium: medium(d)
                case .systemLarge: large(d)
                case .accessoryCircular: circular(d)
                case .accessoryRectangular: rect(d)
                case .accessoryInline: Text("Recovery \(recText(d.rec)) · Bed \(d.bed ?? "–")")
                default: small(d)
                }
            } else { EmptyView2() }
        }
        .pulseBackground()
        .widgetURL(URL(string: "pulse://home"))
    }

    func small(_ d: WData) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text("PULSE").font(.system(size: 11, weight: .heavy)).foregroundColor(.white.opacity(0.5)); Spacer() }
            Ring(value: Double(d.rec ?? 0) / 100, color: P.rec(d.rec), label: "Recovery", text: recText(d.rec), size: 70, line: 8).frame(maxWidth: .infinity)
            HStack {
                Label(hm(d.sleepMin), systemImage: "moon.fill").foregroundColor(P.sleep)
                Spacer()
                Label(strText(d.str), systemImage: "bolt.fill").foregroundColor(P.strain)
            }.font(.system(size: 11, weight: .bold))
        }
    }

    func medium(_ d: WData) -> some View {
        HStack(spacing: 10) {
            Ring(value: Double(d.rec ?? 0) / 100, color: P.rec(d.rec), label: "Recovery", text: recText(d.rec), size: 62, line: 7)
            Ring(value: Double(d.sp ?? 0) / 100, color: P.sleep, label: "Sleep", text: hm(d.sleepMin), size: 62, line: 7)
            Ring(value: (d.str ?? 0) / 21, color: P.strain, label: "Strain", text: strText(d.str), size: 62, line: 7)
            VStack(alignment: .leading, spacing: 5) {
                stat("HRV", d.hrv.map { "\($0)" } ?? "–", "heart.fill", P.rec(d.rec))
                stat("RHR", d.rhr.map { "\($0)" } ?? "–", "waveform.path.ecg", .pink)
                stat("Bed", d.bed ?? "–", "bed.double.fill", P.sleep)
                if d.glu != nil { stat("Glu", gluText(d), "drop.fill", P.teal) }
                if #available(iOSApplicationExtension 17.0, *) {
                    Button(intent: LogCoffeeIntent()) { Label("Coffee", systemImage: "cup.and.saucer.fill").font(.system(size: 10, weight: .bold)) }
                        .tint(.brown)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func large(_ d: WData) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("PULSE").font(.system(size: 12, weight: .heavy)).foregroundColor(.white.opacity(0.5)); Spacer()
                if let u = d.updated { Text(Date(timeIntervalSince1970: u / 1000), style: .relative).font(.system(size: 10)).foregroundColor(.white.opacity(0.4)) } }
            HStack {
                Ring(value: Double(d.rec ?? 0) / 100, color: P.rec(d.rec), label: "Recovery", text: recText(d.rec), size: 74, line: 8)
                Spacer()
                Ring(value: Double(d.sp ?? 0) / 100, color: P.sleep, label: "Sleep", text: hm(d.sleepMin), size: 74, line: 8)
                Spacer()
                Ring(value: (d.str ?? 0) / 21, color: P.strain, label: "Strain", text: strText(d.str), size: 74, line: 8)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Recovery, last 7 days").font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.6))
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(Array((d.week ?? []).enumerated()), id: \.offset) { _, v in
                        RoundedRectangle(cornerRadius: 3).fill(v < 0 ? Color.white.opacity(0.1) : P.rec(v))
                            .frame(height: max(4, CGFloat(max(v, 0)) / 100 * 46))
                    }
                }.frame(height: 46)
            }
            HStack(spacing: 8) {
                tile("Bedtime", d.bed ?? "–", P.sleep)
                tile("Wake", d.wake ?? "–", .yellow)
                tile("Caffeine", "\(d.caf ?? 0) mg", .brown)
                tile(d.gunit == "mmol" ? "Glucose" : "mg/dL", gluText(d), P.teal)
            }
            if let i = d.insight, !i.isEmpty {
                HStack(spacing: 6) { Image(systemName: "lightbulb.fill").foregroundColor(.yellow); Text(i).lineLimit(2) }
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
            }
        }
    }

    func circular(_ d: WData) -> some View {
        Gauge(value: Double(d.rec ?? 0), in: 0...100) { Text("REC") } currentValueLabel: { Text(d.rec.map { "\($0)" } ?? "–") }
            .gaugeStyle(.accessoryCircular)
    }

    func rect(_ d: WData) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Recovery \(recText(d.rec))").font(.headline)
            Text("Sleep \(hm(d.sleepMin)) · Strain \(strText(d.str))").font(.caption)
            Text("Bed \(d.bed ?? "–") · Wake \(d.wake ?? "–")").font(.caption2)
        }
    }

    func stat(_ n: String, _ v: String, _ icon: String, _ c: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9)).foregroundColor(c).frame(width: 12)
            Text(n).font(.system(size: 10)).foregroundColor(.white.opacity(0.55))
            Text(v).font(.system(size: 11, weight: .bold)).foregroundColor(.white)
        }
    }

    func tile(_ n: String, _ v: String, _ c: Color) -> some View {
        VStack(spacing: 2) {
            Text(v).font(.system(size: 13, weight: .bold, design: .rounded)).foregroundColor(c).lineLimit(1).minimumScaleFactor(0.6)
            Text(n).font(.system(size: 9)).foregroundColor(.white.opacity(0.55))
        }.frame(maxWidth: .infinity).padding(.vertical, 7).background(RoundedRectangle(cornerRadius: 10).fill(P.card))
    }
}

struct PulseWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PulseMain", provider: Provider()) { MainView(e: $0) }
            .configurationDisplayName("PULSE")
            .description("Recovery, sleep, strain, bedtime and glucose.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

// MARK: Bedtime widget

struct BedView: View {
    let e: Entry
    var body: some View {
        Group {
            if let d = e.d {
                VStack(alignment: .leading, spacing: 4) {
                    HStack { Image(systemName: "moon.stars.fill").foregroundColor(P.sleep); Text("Tonight").font(.system(size: 11, weight: .bold)).foregroundColor(.white.opacity(0.6)) }
                    Text(d.bed ?? "–").font(.system(size: 34, weight: .heavy, design: .rounded)).foregroundColor(P.sleep)
                    Text("bed for \(hm(d.needMin)) sleep").font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
                    Spacer(minLength: 0)
                    HStack { Image(systemName: "alarm.fill"); Text(d.wake ?? "–") }.font(.system(size: 12, weight: .bold)).foregroundColor(.yellow)
                    if let c = d.cutoff, c > Date().timeIntervalSince1970 * 1000 {
                        HStack(spacing: 3) { Image(systemName: "cup.and.saucer.fill"); Text("until"); Text(Date(timeIntervalSince1970: c / 1000), style: .time) }
                            .font(.system(size: 10, weight: .semibold)).foregroundColor(.brown)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else { EmptyView2() }
        }
        .pulseBackground()
        .widgetURL(URL(string: "pulse://plan"))
    }
}

struct BedWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PulseBed", provider: Provider()) { BedView(e: $0) }
            .configurationDisplayName("PULSE Bedtime")
            .description("When to go to bed, your alarm and caffeine cutoff.")
            .supportedFamilies([.systemSmall])
    }
}

@main
struct PulseWidgets: WidgetBundle {
    var body: some Widget {
        PulseWidget()
        BedWidget()
    }
}
