import Foundation
import UserNotifications
import UIKit
import WidgetKit

/// Widgets, reminders/alarm and quick logs coming back from widgets.
enum Shared {
    static let group = "group.com.pulse.app"
    static var defaults: UserDefaults { UserDefaults(suiteName: group) ?? .standard }
}

final class Extras {
    static func saveWidget(_ json: String) {
        Shared.defaults.set(json, forKey: "widget")
        // fallback copy if the app group is missing
        UserDefaults.standard.set(json, forKey: "widget")
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func takeQuickLogs() -> [[String: Any]] {
        let d = Shared.defaults
        let items = (d.array(forKey: "quickLogs") as? [[String: Any]]) ?? []
        if !items.isEmpty { d.removeObject(forKey: "quickLogs") }
        return items
    }

    static func askNotifications(_ done: @escaping (String) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
            DispatchQueue.main.async { done(ok ? "on" : "off") }
        }
    }

    static func schedule(_ items: [[String: Any]]) {
        let c = UNUserNotificationCenter.current()
        c.getPendingNotificationRequests { reqs in
            let old = reqs.map { $0.identifier }.filter { $0.hasPrefix("pulse.") }
            c.removePendingNotificationRequests(withIdentifiers: old)
            for it in items.prefix(60) {
                guard let id = it["id"] as? String, let t = it["t"] as? Double else { continue }
                let date = Date(timeIntervalSince1970: t / 1000)
                if date < Date() { continue }
                let n = UNMutableNotificationContent()
                n.title = it["title"] as? String ?? "PULSE"
                n.body = it["body"] as? String ?? ""
                let alarm = (it["alarm"] as? Bool) ?? false
                n.sound = alarm ? UNNotificationSound(named: UNNotificationSoundName("alarm.wav")) : .default
                if #available(iOS 15.0, *) { n.interruptionLevel = alarm ? .timeSensitive : .active }
                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
                let trig = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                c.add(UNNotificationRequest(identifier: "pulse." + id, content: n, trigger: trig))
            }
        }
    }
}
