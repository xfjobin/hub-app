import AppIntents
import Combine
import Foundation

/// Siri, Shortcuts and the Action button: "Play today's brief in Hub" opens the app and
/// starts the newest brief, hands-free (for the drive). "Open Hub today" opens the Today tab.
/// The intents only leave a note in IntentRouter; the web view runs it once the page is ready.

struct PlayBriefIntent: AppIntent {
    static let title: LocalizedStringResource = "Play today's brief"
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentRouter.shared.pending = .playBrief
        return .result()
    }
}

struct OpenTodayIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Hub Today"
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentRouter.shared.pending = .openToday
        return .result()
    }
}

struct OpenRemoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open PC Remote"
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        RemoteRouter.shared.open()
        return .result()
    }
}

struct FilmIntent: AppIntent {
    static let title: LocalizedStringResource = "Film for Claude"
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        FilmRouter.shared.open()
        return .result()
    }
}

struct HubShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayBriefIntent(),
                    phrases: ["Play today's brief in \(.applicationName)",
                              "Play my brief in \(.applicationName)",
                              "Play the brief in \(.applicationName)"],
                    shortTitle: "Play today's brief",
                    systemImageName: "play.circle.fill")
        AppShortcut(intent: OpenTodayIntent(),
                    phrases: ["Open \(.applicationName) today",
                              "Show my day in \(.applicationName)"],
                    shortTitle: "Open Today",
                    systemImageName: "sun.max")
        AppShortcut(intent: OpenRemoteIntent(),
                    phrases: ["Open PC Remote in \(.applicationName)",
                              "Control my PC with \(.applicationName)"],
                    shortTitle: "PC Remote",
                    systemImageName: "desktopcomputer")
        AppShortcut(intent: FilmIntent(),
                    phrases: ["Film for Claude in \(.applicationName)",
                              "Film a video in \(.applicationName)"],
                    shortTitle: "Film for Claude",
                    systemImageName: "video")
    }
}

enum HubAction: Equatable {
    case playBrief, openToday
    case openBrief, openReminders   // a tap on an alert (Alerts.swift)

    private var act: String {
        switch self {
        case .playBrief: return "play"
        case .openToday: return "today"
        case .openBrief: return "brief"
        case .openReminders: return "rem"
        }
    }

    /// Page script for the action. It waits (every 300 ms, up to 15 s) until the page's globals
    /// and episode list are there, then acts once; a newer intent cancels an older one still waiting.
    /// Page globals used: showTab, togglePlay, playEpisode, S.episodes, audio, loadState, hubLog (optional).
    var script: String {
        return """
        (() => {
          const act = '\(act)', seq = window.hubIntentSeq = (window.hubIntentSeq || 0) + 1, t0 = Date.now();
          let asked = false, fresh = false;
          const tick = () => {
            if (seq !== window.hubIntentSeq) return;
            let ok = false;
            try {
              ok = typeof showTab === 'function' && typeof togglePlay === 'function';
              if (ok && (act === 'play' || act === 'brief')) {
                const eps = S.episodes || [], d = new Date();
                const today = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
                const isToday = eps.length > 0 && eps[0].id === today;
                // The list may be a cached or hours-old copy: fetch it once so the newest brief is the one that plays.
                if (!isToday && !asked) {
                  asked = true;
                  if (typeof loadState === 'function') Promise.resolve(loadState(false)).catch(() => {}).then(() => { fresh = true; });
                  else fresh = true;
                }
                ok = eps.length > 0 && (isToday || fresh || Date.now() - t0 > 6000);
              }
            } catch (e) { ok = false; }
            if (!ok && Date.now() - t0 < 15000) { setTimeout(tick, 300); return; }
            try {
              if (window.hubLog) window.hubLog('intent ' + act);
              if (act === 'today' || act === 'rem') { showTab(act); return; }
              showTab('brief');
              const ep = S.episodes && S.episodes[0], n = new Date();
              if (act === 'brief') {   // the alert is set ahead of time: say so when this morning's brief isn't there
                const td = n.getFullYear() + '-' + String(n.getMonth() + 1).padStart(2, '0') + '-' + String(n.getDate()).padStart(2, '0');
                if (!ep || ep.id < td) toast(L('Today\u{2019}s brief isn\u{2019}t in yet.'));
                return;
              }
              if (ep && typeof playEpisode === 'function') playEpisode(ep);
              else if (audio.paused) togglePlay();
            } catch (e) { console.log('hub intent', e); }
          };
          tick();
        })();
        """
    }
}

/// The one place an intent leaves its action for the web view. Used on the main thread only
/// (intents perform on the main actor; the web view reads it on the main queue).
final class IntentRouter: ObservableObject {
    static let shared = IntentRouter()
    @Published var pending: HubAction?

    private init() {
        // Simulator tests: -hubIntent play | today | brief | rem acts as if the intent had just run.
        switch UserDefaults.standard.string(forKey: "hubIntent") {
        case "play": pending = .playBrief
        case "today": pending = .openToday
        case "brief": pending = .openBrief
        case "rem": pending = .openReminders
        default: break
        }
    }
}
