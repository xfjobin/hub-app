import AVFoundation
import SwiftUI

@main
struct HubApp: App {
    @StateObject private var store = LinkStore()

    init() {
        // Spoken audio that keeps playing with the screen locked, in the car, and
        // with the silent switch on.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: LinkStore

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let link = store.link {
                HubWebView(link: link) { store.problem = $0; store.link = nil }
                    .ignoresSafeArea()
            } else {
                SetupView()
            }
        }
    }
}
