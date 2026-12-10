import AVFoundation
import SwiftUI

@main
struct HubApp: App {
    @StateObject private var store = LinkStore()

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
    }
}

struct RootView: View {
    @EnvironmentObject var store: LinkStore

    var body: some View {
        ZStack {
            Color("LaunchBackground").ignoresSafeArea()   // follows light/dark, like the page
            if let link = store.link {
                HubWebView(link: link) { store.problem = $0; store.link = nil }
                    .ignoresSafeArea()
            } else {
                SetupView()
            }
        }
    }
}
