import EventKit
import Foundation
import WebKit

/// What the Hub page can ask the app for, via
/// `await webkit.messageHandlers.hub.postMessage({op: ..., ...})`.
///   reminders          -> open reminders straight from the phone (live, no server)
///   complete {id}      -> mark one reminder done
final class NativeBridge: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return replyHandler(nil, "bad message")
        }
        Task { @MainActor in
            do {
                switch op {
                case "reminders":
                    replyHandler(try await Reminders.shared.open().map(\.json), nil)
                case "complete":
                    guard let id = body["id"] as? String else { return replyHandler(nil, "no id") }
                    try await Reminders.shared.complete(id)
                    replyHandler(true, nil)
                default:
                    replyHandler(nil, "unknown op \(op)")
                }
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }
}

struct ReminderItem: Sendable {
    let id: String
    let title: String
    let due: String?
    let list: String
    let priority: String

    var json: [String: Any] {
        ["id": id, "title": title, "due": due ?? NSNull(), "list": list, "priority": priority]
    }
}

enum BridgeError: LocalizedError {
    case noAccess, notFound
    var errorDescription: String? {
        switch self {
        case .noAccess: return "No access to Reminders (Settings > Hub > Reminders)."
        case .notFound: return "That reminder no longer exists."
        }
    }
}

@MainActor
final class Reminders {
    static let shared = Reminders()
    let store = EKEventStore()

    private func access() async -> Bool {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: return true
        case .notDetermined: return (try? await store.requestFullAccessToReminders()) ?? false
        default: return false
        }
    }

    func open() async throws -> [ReminderItem] {
        guard await access() else { throw BridgeError.noAccess }
        return await Self.fetchOpen(store)
    }

    // Not on the main actor: EventKit calls back on its own queue.
    nonisolated private static func fetchOpen(_ store: EKEventStore) async -> [ReminderItem] {
        let pred = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        return await withCheckedContinuation { (c: CheckedContinuation<[ReminderItem], Never>) in
            store.fetchReminders(matching: pred) { found in
                let iso = ISO8601DateFormatter()
                iso.timeZone = .current
                iso.formatOptions = [.withInternetDateTime]
                let cal = Calendar.current
                let items = (found ?? []).map { r -> ReminderItem in
                    var due: String?
                    if var dc = r.dueDateComponents {
                        if dc.hour == nil { dc.hour = 0; dc.minute = 0 }   // date only: local midnight
                        dc.calendar = cal
                        if dc.timeZone == nil { dc.timeZone = .current }
                        if let d = cal.date(from: dc) { due = iso.string(from: d) }
                    }
                    let p: String
                    switch r.priority {
                    case 1...4: p = "high"
                    case 5: p = "medium"
                    case 6...9: p = "low"
                    default: p = "none"
                    }
                    return ReminderItem(id: r.calendarItemIdentifier, title: r.title ?? "",
                                        due: due, list: r.calendar?.title ?? "", priority: p)
                }
                c.resume(returning: items)
            }
        }
    }

    func complete(_ id: String) async throws {
        guard await access() else { throw BridgeError.noAccess }
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { throw BridgeError.notFound }
        r.isCompleted = true
        try store.save(r, commit: true)
    }
}
