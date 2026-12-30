import Combine
import UIKit
import UserNotifications

/// What an alert does once it's on the screen (Notifier.swift schedules them): its buttons, and where a tap goes.
///
/// Reminders (rm:), chores (ch:) and bins (bin:) wait for Xavier like Apple Reminders' alerts: Time Sensitive (they stay
/// on the lock screen and get past a Focus), with two buttons, and they stay until the thing is ticked, on the alert or in
/// the Hub (Notifier.clear). What no app can set is the banner style while the phone is in use: Persistent is his to
/// choose in iPhone Settings (bridge ops notify.style and notify.settings).
///   Done       -> POST <base>/api/hub/alerts/done {id, day}; no network: kept and sent at the next chance (flush).
///                 A bin's tick lives on this phone: kept for the page (notify.acts) and in the skip list.
///   In 1 hour  -> the same alert again an hour later, as snz:<id>, kept through every new plan until its thing is done
///   Play       -> on the Daily Brief's alert (brief:): opens the app and starts the brief
/// A tap on the alert itself opens the tab it is about.
@MainActor
enum Alerts {
    static let done = "hub.done", later = "hub.later", play = "hub.play"
    private static let todo = "hub.todo", brief = "hub.brief"
    private static let queueKey = "hubAlertQueue", binsKey = "hubAlertBins"
    nonisolated static let snooze = "snz:"
    /// Posted when a Done has reached the server: the web view tells the page to reload its reminders and chores.
    nonisolated static let sent = Notification.Name("hubAlertsSent")
    private static var sending = false

    /// The button titles follow the Hub's language: called at launch and on lang.set.
    static func register() {
        let fr = UserDefaults.standard.string(forKey: "hubLang") == "fr"
        let a = UNNotificationAction(identifier: done, title: fr ? "Fait" : "Done",
                                     icon: UNNotificationActionIcon(systemImageName: "checkmark.circle"))
        let b = UNNotificationAction(identifier: later, title: fr ? "Dans 1 heure" : "In 1 hour",
                                     icon: UNNotificationActionIcon(systemImageName: "clock"))
        let c = UNNotificationAction(identifier: play, title: fr ? "Écouter" : "Play", options: [.foreground],
                                     icon: UNNotificationActionIcon(systemImageName: "play.circle"))
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: todo, actions: [a, b], intentIdentifiers: []),
            UNNotificationCategory(identifier: brief, actions: [c], intentIdentifiers: [])])
    }

    /// The thing an alert is about, whichever of its alerts this is: rm:<id>:<n> and snz:rm:<id>:<n> -> rm:<id>.
    nonisolated static func subject(_ id: String) -> String {
        let s = id.hasPrefix(snooze) ? String(id.dropFirst(snooze.count)) : id
        let p = s.split(separator: ":", omittingEmptySubsequences: false)
        return p.count > 2 ? p.prefix(2).joined(separator: ":") : s
    }

    /// Waits for him: stays until it's ticked.
    nonisolated static func waits(_ subject: String) -> Bool {
        ["rm:", "ch:", "bin:"].contains { subject.hasPrefix($0) }
    }

    /// Buttons, level and grouping by kind (Notifier.add).
    static func dress(_ c: UNMutableNotificationContent, id: String) {
        let s = subject(id)
        c.threadIdentifier = s   // a reminder's nudges stack under one alert
        if waits(s) {
            c.categoryIdentifier = todo
            c.interruptionLevel = .timeSensitive
        } else if s.hasPrefix("brief:") {
            c.categoryIdentifier = brief
        }
    }

    // MARK: a press

    /// `day`: the day the alert showed (yyyy-MM-dd). Returns what happened, for the simulator test.
    @discardableResult
    static func handle(_ request: UNNotificationRequest, action: String, day: String) async -> String {
        let id = request.identifier, s = subject(id)
        switch action {
        case done where waits(s):
            await Notifier.shared.remove(subject: s)
            if s.hasPrefix("bin:") {
                let pickup = String(s.dropFirst(4)), d = UserDefaults.standard
                d.set((d.stringArray(forKey: binsKey) ?? []) + [pickup], forKey: binsKey)
                Notifier.shared.skip(s)
                NotificationCenter.default.post(name: sent, object: nil)
                return "bin"
            }
            queue.append(["id": s, "day": day])
            return await flush() ? "sent" : "queued"
        case later where waits(s):
            await Notifier.shared.again(request, in: 3600)
            return "later"
        case play:
            IntentRouter.shared.pending = .playBrief
            return "play"
        case UNNotificationDefaultActionIdentifier:
            IntentRouter.shared.pending = s.hasPrefix("brief:") ? .openBrief : waits(s) ? .openReminders : .openToday
            return "open"
        default:
            return "none"
        }
    }

    /// Bins ticked from an alert, for the page's own list; handed over once.
    static func takeBins() -> [String] {
        let out = UserDefaults.standard.stringArray(forKey: binsKey) ?? []
        UserDefaults.standard.removeObject(forKey: binsKey)
        return out
    }

    // MARK: the Dones on their way to the server

    private static var queue: [[String: String]] {
        get { UserDefaults.standard.array(forKey: queueKey) as? [[String: String]] ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: queueKey) }
    }

    static var waiting: Int { queue.count }

    /// Sends what's queued, oldest first. An answer from the server, yes or no, settles one (no: it doesn't know the
    /// reminder any more); no answer or a server error keeps it for the next time. True when nothing is left.
    @discardableResult
    static func flush() async -> Bool {
        guard !sending, !queue.isEmpty else { return queue.isEmpty }
        guard let link = Refresher.link(), let url = URL(string: "\(link.base)/api/hub/alerts/done") else { return false }
        sending = true
        defer { sending = false }
        var any = false
        while let next = queue.first {
            var r = URLRequest(url: url, timeoutInterval: 20)   // the server may be waking up
            r.httpMethod = "POST"
            r.setValue("Bearer \(link.token)", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: next)
            guard let (_, answer) = try? await URLSession.shared.data(for: r),
                  let code = (answer as? HTTPURLResponse)?.statusCode, code < 500, code != 401, code != 404, code != 429
            else { break }   // 404 too: a server without this route yet
            queue = Array(queue.dropFirst())
            any = true
        }
        if any { NotificationCenter.default.post(name: sent, object: nil) }
        return queue.isEmpty
    }
}

/// iOS hands every tap and button press here, also when it had to start the app for it.
final class AlertDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AlertDelegate()

    /// The Hub is open: show the alert anyway (without this iOS drops it silently).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let request = response.notification.request, action = response.actionIdentifier
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let day = f.string(from: response.notification.date)
        DispatchQueue.main.async {
            // Done from the lock screen: iOS gives a short while in the background, enough for one call and a new plan.
            // Cut short, the Done stays queued and goes out the next time.
            var task = UIBackgroundTaskIdentifier.invalid
            let end = {
                guard task != .invalid else { return }
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
            task = UIApplication.shared.beginBackgroundTask(withName: "alert", expirationHandler: end)
            Task { @MainActor in
                let what = await Alerts.handle(request, action: action, day: day)
                done()
                if what == "sent" { await Refresher.runQuiet() }   // the badge and the next alerts follow
                end()
            }
        }
    }
}
