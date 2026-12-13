import Foundation
import UserNotifications

/// Local notifications the Hub page schedules through the bridge (NativeBridge):
///   notify.status                         -> "authorized" | "provisional" | "denied" | "notDetermined"
///   notify.set {items: [{id, at, title, body}], ask: Bool?, skip: [id]?}
///                                         -> {status, scheduled: n}. Replaces every pending notification
///                                            with the items whose `at` (ISO 8601 with offset) is still ahead,
///                                            earliest first, at most 60 in all. Pending `drive:` alerts (only
///                                            the background refresh makes them) are kept. Permission is asked
///                                            only when `ask` is true and iOS hasn't asked yet; not asked yet
///                                            and no `ask`: nothing is scheduled (and nothing removed). Not
///                                            allowed: every pending one is removed. `skip` (ids the server's
///                                            plan must not bring back) is kept for the background refresh.
///   apply (background refresh, Refresher.swift): never asks; per kind the server's plan covers
///                                            (`bin:`, `ch:`, `drive:`, `rm:`, `rd:`), replaces that kind's pending alerts.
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
    private static let skipKey = "hubNotifySkip"
    /// Kinds the server's notify plan covers: parts key -> id prefix.
    private static let kinds = ["bins": "bin:", "chores": "ch:", "drive": "drive:", "reminders": "rm:", "reading": "rd:"]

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

    func set(_ items: [[String: Any]], ask: Bool, skip: [String]? = nil) async throws -> [String: Any] {
        if let skip { UserDefaults.standard.set(skip, forKey: Self.skipKey) }
        var st = await status()
        if st == "notDetermined" {
            guard ask else { return ["status": st, "scheduled": 0] }
            let opts: UNAuthorizationOptions = UserDefaults.standard.bool(forKey: "hubNotifyTest")
                ? [.alert, .sound, .badge, .provisional] : [.alert, .sound, .badge]
            _ = try await center.requestAuthorization(options: opts)
            st = await status()
        }
        guard st == "authorized" || st == "provisional" else {
            center.removeAllPendingNotificationRequests()
            return ["status": st, "scheduled": 0]
        }
        // The page doesn't plan the drive alerts: keep the ones the background refresh scheduled.
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        let kept = pending.filter { $0.hasPrefix("drive:") }
        center.removePendingNotificationRequests(withIdentifiers: pending.filter { !$0.hasPrefix("drive:") })

        var n = 0
        for i in Self.due(items).prefix(max(0, Self.maxItems - kept.count)) {
            try await add(i)
            n += 1
        }
        return ["status": st, "scheduled": n]
    }

    /// The background refresh's plan (GET /api/hub/notify-plan): {items: [{id, at, title, body}],
    /// parts: {bins, chores, drive, reminders, reading}}. For each kind whose part is true, its pending alerts are replaced by
    /// the plan's (minus the ids in the stored skip list); a kind that is false or missing is left alone.
    /// Never asks: not allowed -> {status, scheduled: 0} and nothing changes. -> {status, scheduled, kept}
    func apply(items: [[String: Any]], parts: [String: Any]) async -> [String: Any] {
        let st = await status()
        guard st == "authorized" || st == "provisional" else { return ["status": st, "scheduled": 0] }
        let on = Self.kinds.filter { parts[$0.key] as? Bool == true }.map(\.value)
        let covered = { (id: String) in on.contains { id.hasPrefix($0) } }
        let skip = Set(UserDefaults.standard.stringArray(forKey: Self.skipKey) ?? [])

        let pending = await center.pendingNotificationRequests().map(\.identifier)
        let gone = pending.filter(covered)
        center.removePendingNotificationRequests(withIdentifiers: gone)
        let kept = pending.count - gone.count

        var n = 0
        let fresh = Self.due(items).filter { covered($0.id) && !skip.contains($0.id) }
        for i in fresh.prefix(max(0, Self.maxItems - kept)) {
            if (try? await add(i)) != nil { n += 1 }
        }
        return ["status": st, "scheduled": n, "kept": kept]
    }

    private typealias Item = (id: String, at: Date, title: String, body: String)

    /// The items whose `at` is still ahead, earliest first.
    private static func due(_ items: [[String: Any]]) -> [Item] {
        let now = Date()
        return items.compactMap { i -> Item? in
            guard let id = i["id"] as? String, let at = i["at"] as? String, let d = parse(at), d > now
            else { return nil }
            return (id, d, i["title"] as? String ?? "", i["body"] as? String ?? "")
        }
        .sorted { $0.at < $1.at }
    }

    private func add(_ i: Item) async throws {
        let c = UNMutableNotificationContent()
        c.title = i.title
        c.body = i.body
        c.sound = .default
        let when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: i.at)   // current time zone
        let trigger = UNCalendarNotificationTrigger(dateMatching: when, repeats: false)
        try await center.add(UNNotificationRequest(identifier: i.id, content: c, trigger: trigger))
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
