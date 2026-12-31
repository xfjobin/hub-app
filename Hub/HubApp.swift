import AVFoundation
import SwiftUI
import UserNotifications

@main
struct HubApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = LinkStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Audio that keeps playing with the screen locked and with the silent switch on.
        // Plain playback category: the web view manages the session itself, and the
        // long-form route policy kept its audio from playing.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
        }
        // Background refresh of the alerts (Refresher.swift): iOS decides when it runs.
        .backgroundTask(.appRefresh(Refresher.taskID)) {
            Refresher.schedule()
            await Refresher.runQuiet()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { Refresher.schedule() }
            if phase == .active {
                Task { await Alerts.flush() }
                FilmStore.shared.resume()   // a video whose words or pictures aren't sent yet (FilmStore.swift)
            }
        }
    }
}

/// The Hub stays portrait, PC Remote can turn sideways; and the Home Screen quick action
/// (press and hold the Hub icon: "PC Remote", "Film for Claude").
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientations: UIInterfaceOrientationMask = .portrait
    static let remoteAction = "com.xfjobin.hub.remote"
    static let filmAction = "com.xfjobin.hub.film"

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = AlertDelegate.shared   // before launch ends: a tap may be what started the app
        MainActor.assumeIsolated { Alerts.register() }
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { _ = Self.quickAction(item) }
        let c = UISceneConfiguration(name: nil, sessionRole: session.role)
        c.delegateClass = SceneDelegate.self
        return c
    }

    static func quickAction(_ item: UIApplicationShortcutItem) -> Bool {
        switch item.type {
        case remoteAction: MainActor.assumeIsolated { RemoteRouter.shared.open() }
        case filmAction: MainActor.assumeIsolated { FilmRouter.shared.open() }
        default: return false
        }
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientations
    }

    @MainActor
    static func allowLandscape(_ on: Bool) {
        orientations = on ? .allButUpsideDown : .portrait
        apply(on ? nil : .portrait)
    }

    /// PC Remote's rotate button: turns the screen even with the iPhone's rotation lock on.
    static func force(landscape: Bool) {
        orientations = landscape ? .landscape : .allButUpsideDown
        apply(landscape ? .landscapeRight : .portrait)
    }

    private static func apply(_ to: UIInterfaceOrientationMask?) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows {
                var vc = w.rootViewController
                while let v = vc {   // the presented screen (PC Remote is a full-screen cover) decides too
                    v.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = v.presentedViewController
                }
            }
            if let to { scene.requestGeometryUpdate(.iOS(interfaceOrientations: to)) { _ in } }
        }
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(AppDelegate.quickAction(shortcutItem))
    }
}

struct RootView: View {
    @EnvironmentObject var store: LinkStore
    @ObservedObject private var remote = RemoteRouter.shared
    @ObservedObject private var film = FilmRouter.shared
    /// Simulator test only: -remoteTest <pairing code> opens PC Remote and runs its self-test.
    /// Same for -filmTest <path of a video>: Film for Claude works on that video instead of the camera's.
    #if targetEnvironment(simulator)
    private let remoteTest = UserDefaults.standard.string(forKey: "remoteTest")
    private let filmTest = UserDefaults.standard.string(forKey: "filmTest")
    #else
    private let remoteTest: String? = nil
    private let filmTest: String? = nil
    #endif

    var body: some View {
        ZStack {
            Color("LaunchBackground").ignoresSafeArea()   // follows light/dark, like the page
            if #available(iOS 18.0, *) {
                TranslatorHost()   // invisible: holds the on-device translation session (Translator.swift)
            }
            if let link = store.link {
                HubWebView(link: link) { store.problem = $0; store.link = nil }
                    .ignoresSafeArea()
            } else {
                SetupView()
            }
        }
        .onOpenURL { RemoteRouter.shared.handle($0) }
        .onAppear {
            if remoteTest != nil { remote.show = true }
            if filmTest != nil { film.show = true }
        }
        .fullScreenCover(isPresented: $remote.show) {
            RemoteView(router: remote, testLink: remoteTest)
        }
        .background {   // a second cover on the same view would replace the first
            Color.clear.fullScreenCover(isPresented: $film.show) { FilmView(router: film, testClip: filmTest) }
        }
    }
}
