import EventKit
import Foundation
import LocalAuthentication
import UIKit
import UserNotifications
import WebKit

/// What the Hub page can ask the app for, via
/// `await webkit.messageHandlers.hub.postMessage({op: ..., ...})`.
///   reminders          -> open reminders straight from the phone (live, no server)
///   complete {id}      -> mark one reminder done
///   notify.status      -> "authorized" | "provisional" | "denied" | "notDetermined"
///   notify.set {items: [{id, at, title, body}], ask: Bool?, skip: [id]?} -> {status, scheduled: n}
///                         (replaces the pending local notifications, keeping the background refresh's `drive:`
///                         ones; asks permission only with ask: true; `skip` is stored for the refresh)
///   notify.refresh     -> {status, scheduled, kept} or {error}: runs the background refresh now (Refresher.swift)
///   notify.style, notify.settings, notify.acts: banner style, its page in iPhone Settings, bins ticked on an alert (Notifier.swift)
///   notify.pending     -> [{id, at, title, body}] sorted by time
///   haptic {style?: "light" | "medium" | "soft" | "rigid" | "selection" | "success" | "warning" | "error"}
///                      -> true (default and unknown styles: light)
///   badge.set {count}  -> {status, count} (only when notifications are authorized or provisional; never asks)
///   badge.get          -> the last badge count set (0 if none)
///   translate {texts: [String], from: "en" | "fr" | "", to: "en" | "fr"} -> [String], same order, on the phone
///                      (Apple's Translation framework, iOS 18+; errors on iOS 17 and the page asks the server)
///   film.open          -> true: opens Film for Claude, which starts filming (FilmView.swift)
///   pc {action: "state" | "lock" | "dark" | "light" | "unlock" | "shutdown"} -> {ok, ...} (HubPC.swift)
///   lang.set {lang: "en" | "fr"} -> true: the Hub's language, kept for the background refresh's alerts
///   auth {reason?}     -> {ok} or {ok: false, cancelled?, error?}: Face ID, or the iPhone passcode (the page's
///                         lock on past briefs, which talk money). Errors when the phone has no passcode at all.
/// Details and the `-hubNotifyTest 1` simulator hook: Notifier.swift.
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
                case "notify.status":
                    replyHandler(await Notifier.shared.status(), nil)
                case "notify.set":
                    let items = body["items"] as? [[String: Any]] ?? []
                    replyHandler(try await Notifier.shared.set(items, ask: body["ask"] as? Bool ?? false,
                                                               skip: body["skip"] as? [String]), nil)
                case "notify.refresh":
                    replyHandler(await Refresher.run(), nil)
                case "notify.pending":
                    replyHandler(await Notifier.shared.pending(), nil)
                case "notify.style":
                    replyHandler(await Notifier.shared.style(), nil)
                case "notify.settings":
                    guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return replyHandler(nil, "no settings") }
                    replyHandler(await UIApplication.shared.open(url), nil)
                case "notify.acts":
                    replyHandler(["bins": Alerts.takeBins()], nil)
                #if targetEnvironment(simulator)
                case "notify.press":   // the simulator can't press an alert's button: the test does it here
                    let id = body["id"] as? String ?? "", action = body["action"] as? String ?? ""
                    let what = await Notifier.shared.press(id, action == "tap" ? UNNotificationDefaultActionIdentifier : action,
                                                           day: body["day"] as? String ?? "")
                    replyHandler("\(what) waiting=\(Alerts.waiting)", nil)
                case "notify.delivered":
                    replyHandler(await Notifier.shared.delivered(), nil)
                #endif
                case "haptic":
                    Self.haptic(body["style"] as? String ?? "light")
                    replyHandler(true, nil)
                case "badge.set":
                    guard let count = (body["count"] as? NSNumber)?.intValue else { return replyHandler(nil, "no count") }
                    replyHandler(try await Notifier.shared.setBadge(count), nil)
                case "badge.get":
                    replyHandler(Notifier.shared.badge, nil)
                case "translate":
                    let texts = body["texts"] as? [String] ?? []
                    let to = body["to"] as? String ?? "en"
                    replyHandler(try await HubTranslation.translate(texts, from: body["from"] as? String ?? "", to: to), nil)
                case "remote.open":   // the Hub page's PC Remote button
                    RemoteRouter.shared.open()
                    replyHandler(RemoteVault.load() != nil, nil)
                case "film.has":    // the page shows its camera button only when the app answers this
                    replyHandler(true, nil)
                case "film.open":   // the Hub page's camera button: films right away (FilmView.swift)
                    FilmRouter.shared.open()
                    replyHandler(true, nil)
                case "pc":   // the PC pop-up's buttons (HubPC.swift)
                    replyHandler(await HubPC.run(body["action"] as? String ?? ""), nil)
                case "auth":
                    replyHandler(await Self.auth(body["reason"] as? String ?? "Unlock past briefs"), nil)
                case "lang.set":
                    let lang = body["lang"] as? String == "fr" ? "fr" : "en"
                    UserDefaults.standard.set(lang, forKey: "hubLang")
                    Alerts.register()   // the buttons' language
                    replyHandler(true, nil)
                default:
                    replyHandler(nil, "unknown op \(op)")
                }
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    /// Face ID with the iPhone passcode as the fallback. No passcode on the phone means no lock: say so.
    @MainActor private static func auth(_ reason: String) async -> [String: Any] {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use passcode"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            return ["ok": false, "error": "Set a passcode on this iPhone to unlock past briefs"]
        }
        do {
            return ["ok": try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)]
        } catch {
            let code = (error as? LAError)?.code
            let cancelled = code == .userCancel || code == .appCancel || code == .systemCancel
            return ["ok": false, "cancelled": cancelled, "error": cancelled ? "" : error.localizedDescription]
        }
    }

    // Generators are kept and re-prepared after each use, so the tap lands on the same frame as
    // the page's visual change (apple-design: causality and harmony).
    @MainActor private static let light = UIImpactFeedbackGenerator(style: .light)
    @MainActor private static let medium = UIImpactFeedbackGenerator(style: .medium)
    @MainActor private static let soft = UIImpactFeedbackGenerator(style: .soft)
    @MainActor private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    @MainActor private static let selection = UISelectionFeedbackGenerator()
    @MainActor private static let notice = UINotificationFeedbackGenerator()

    @MainActor private static func haptic(_ style: String) {
        switch style {
        case "success": notice.notificationOccurred(.success); notice.prepare()
        case "warning": notice.notificationOccurred(.warning); notice.prepare()
        case "error": notice.notificationOccurred(.error); notice.prepare()
        case "selection": selection.selectionChanged(); selection.prepare()
        case "medium": medium.impactOccurred(); medium.prepare()
        case "soft": soft.impactOccurred(); soft.prepare()
        case "rigid": rigid.impactOccurred(); rigid.prepare()
        default: light.impactOccurred(); light.prepare()   // "light" and anything unknown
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
