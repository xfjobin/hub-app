import AVFoundation
import SwiftUI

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
        }
    }
}

/// Only for the orientation: the Hub stays portrait, PC Remote can turn sideways.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientations: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientations
    }

    @MainActor
    static func allowLandscape(_ on: Bool) {
        orientations = on ? .allButUpsideDown : .portrait
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows { w.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            if !on { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in } }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: LinkStore
    @ObservedObject private var remote = RemoteRouter.shared
    /// Simulator test only: -remoteTest <pairing link> opens PC Remote and runs its self-test.
    private let remoteTest = UserDefaults.standard.string(forKey: "remoteTest").flatMap(URL.init(string:))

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
        .onAppear { if remoteTest != nil { remote.show = true } }
        .fullScreenCover(isPresented: $remote.show) {
            RemoteView(router: remote, testLink: remoteTest)
        }
    }
}
