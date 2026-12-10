import Foundation
import UserNotifications

/// Local notifications the Hub page schedules through the bridge (NativeBridge):
///   notify.status                         -> "authorized" | "provisional" | "denied" | "notDetermined"
///   notify.set {items: [{id, at, title, body}], ask: Bool?}
///                                         -> {status, scheduled: n}. Replaces every pending notification
///                                            with the items whose `at` (ISO 8601 with offset) is still ahead,
///                                            earliest first, at most 60. Permission is asked only when
///                                            `ask` is true and iOS hasn't asked yet; not asked yet and no
///                                            `ask`: nothing is scheduled (and nothing removed).
///   notify.pending                        -> [{id, at, title, body}] sorted by time
///   badge.set {count}                     -> {status, count}. Sets the app icon badge only when notifications
///                                            are authorized or provisional (never asks); count is what was
///                                            set, or the last stored count when not allowed.
///   badge.get                             -> the last count set (0 if none), kept in UserDefaults
/// Never asks for permission at launch: only a notify.set with ask: true does.
/// Test hook: launch argument `-hubNotifyTest 1` asks for provisional permission instead
/// (no system prompt, so the simulator test can schedule without a tap).
@MainActor
final class Notifier {
    static let shared = Notifier()
    private let center = UNUserNotificationCenter.current()
    static let maxItems = 60   // iOS keeps at most 64 pending

    private static func iso() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    private static func parse(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    private static func name(_ s: UNAuthorizationStatus) -> String {
        switch s {
        case .authorized, .ephemeral: return "authorized"
        case .provisional: return "provisional"
        case .denied: return "denied"
        case .notDetermined: return "notDetermined"
        @unknown default: return "denied"
        }
    }

    func status() async -> String {
        Self.name(await center.notificationSettings().authorizationStatus)
    }

    func set(_ items: [[String: Any]], ask: Bool) async throws -> [String: Any] {
        var st = await status()
        if st == "notDetermined" {
            guard ask else { return ["status": st, "scheduled": 0] }
            let opts: UNAuthorizationOptions = UserDefaults.standard.bool(forKey: "hubNotifyTest")
                ? [.alert, .sound, .badge, .provisional] : [.alert, .sound, .badge]
            _ = try await center.requestAuthorization(options: opts)
            st = await status()
        }
        center.removeAllPendingNotificationRequests()
        guard st == "authorized" || st == "provisional" else { return ["status": st, "scheduled": 0] }

        let now = Date()
        let due = items.compactMap { i -> (String, Date, String, String)? in
            guard let id = i["id"] as? String, let at = i["at"] as? String, let d = Self.parse(at), d > now
            else { return nil }
            return (id, d, i["title"] as? String ?? "", i["body"] as? String ?? "")
        }
        .sorted { $0.1 < $1.1 }
        .prefix(Self.maxItems)

        let cal = Calendar.current   // current time zone
        var n = 0
        for (id, d, title, body) in due {
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            c.sound = .default
            let when = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
            let trigger = UNCalendarNotificationTrigger(dateMatching: when, repeats: false)
            try await center.add(UNNotificationRequest(identifier: id, content: c, trigger: trigger))
            n += 1
        }
        return ["status": st, "scheduled": n]
    }

    func pending() async -> [[String: Any]] {
        let iso = Self.iso()
        let found = await center.pendingNotificationRequests().map { r -> (Date, [String: Any]) in
            let d = (r.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() ?? .distantFuture
            let at: Any = d == .distantFuture ? NSNull() : iso.string(from: d)
            return (d, ["id": r.identifier, "at": at, "title": r.content.title, "body": r.content.body])
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static let badgeKey = "hubBadgeCount"

    var badge: Int { UserDefaults.standard.integer(forKey: Self.badgeKey) }

    func setBadge(_ count: Int) async throws -> [String: Any] {
        let st = await status()
        guard st == "authorized" || st == "provisional" else { return ["status": st, "count": badge] }
        let n = max(0, count)
        try await center.setBadgeCount(n)
        UserDefaults.standard.set(n, forKey: Self.badgeKey)
        return ["status": st, "count": n]
    }
}
