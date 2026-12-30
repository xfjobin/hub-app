import BackgroundTasks
import Foundation

/// Background refresh: iOS wakes the app now and then (it decides when: not a guaranteed alert time)
/// and the app fetches GET <base>/api/hub/notify-plan with the Hub token, then hands the plan to
/// Notifier.apply, which replaces the pending alerts of the kinds the plan covers (bins, chores, drive, reminders,
/// reading, the brief) and clears the alerts of what's been done,
/// then sets the app icon badge from the plan's "badge" count when the server sends one.
/// The same run is the bridge op notify.refresh. No link, an error, a non-200 answer (an older server
/// answers 404) or a bad plan: {error} and nothing changes. Never asks for notification permission.
@MainActor
enum Refresher {
    nonisolated static let taskID = "com.xfjobin.hub.refresh"   // also in project.yml (BGTaskSchedulerPermittedIdentifiers)

    /// Asks iOS for the next run, an hour from now at the earliest. Fails quietly (the simulator can't).
    nonisolated static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Same order as LinkStore.init: the test link, then the Keychain.
    static func link() -> HubLink? {
        if let test = UserDefaults.standard.string(forKey: "hubLink"), let l = HubLink.parse(test) { return l }
        return Keychain.get("hub-link").flatMap(HubLink.parse)
    }

    static func run() async -> [String: Any] {
        guard let link = link() else { return ["error": "no link"] }
        await Alerts.flush()   // a Done pressed without network goes first: the plan must know about it
        let lang = UserDefaults.standard.string(forKey: "hubLang") == "fr" ? "?lang=fr" : ""
        guard let url = URL(string: "\(link.base)/api/hub/notify-plan\(lang)") else { return ["error": "bad link"] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(link.token)", forHTTPHeaderField: "Authorization")
        let answer: (Data, URLResponse)
        do {
            answer = try await URLSession.shared.data(for: request)
        } catch {
            return ["error": error.localizedDescription]
        }
        let code = (answer.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { return ["error": "HTTP \(code)"] }
        guard let plan = (try? JSONSerialization.jsonObject(with: answer.0)) as? [String: Any],
              let items = plan["items"] as? [[String: Any]], let parts = plan["parts"] as? [String: Any]
        else { return ["error": "bad plan"] }
        var out = await Notifier.shared.apply(items: items, parts: parts, open: plan["open"] as? [String])
        // The app icon badge: what's waiting today (Hub reminders due or overdue + today's chores). A server without
        // "badge", or a plan that couldn't count, keeps the last badge. setBadge never asks for permission.
        if let n = (plan["badge"] as? NSNumber)?.intValue, n >= 0,
           let b = try? await Notifier.shared.setBadge(n) {
            out["badge"] = b["count"] ?? n
        }
        return out
    }

    static func runQuiet() async {
        _ = await run()
    }
}
