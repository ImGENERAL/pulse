import AppIntents
import WidgetKit

@available(iOS 17.0, *)
struct LogCoffeeIntent: AppIntent {
    static var title: LocalizedStringResource = "Log coffee"
    static var description = IntentDescription("Adds a coffee (95 mg caffeine) to PULSE at the current time.")

    func perform() async throws -> some IntentResult {
        let d = UserDefaults(suiteName: "group.com.pulse.app") ?? .standard
        var items = (d.array(forKey: "quickLogs") as? [[String: Any]]) ?? []
        items.append(["k": "caffeine", "t": Date().timeIntervalSince1970 * 1000, "amt": 95, "src": "widget"])
        d.set(items, forKey: "quickLogs")
        if let s = d.string(forKey: "widget"), var obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] {
            obj["caf"] = ((obj["caf"] as? Int) ?? 0) + 95
            if let data = try? JSONSerialization.data(withJSONObject: obj), let out = String(data: data, encoding: .utf8) { d.set(out, forKey: "widget") }
        }
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}
