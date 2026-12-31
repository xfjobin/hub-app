import SwiftUI
import UIKit

/// Film for Claude, the approved mockup (Dec 31 2026): it films right away, stop, "Ready for Claude", Ask Claude.
struct FilmView: View {
    @ObservedObject var router: FilmRouter
    var testClip: String?      // simulator test: a finished video instead of the camera
    @State private var done: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let done {
                FilmDone(id: done, close: { router.show = false }, open: { self.done = $0 })
            } else if testClip == nil {
                FilmTake(close: { router.show = false }, finished: { done = $0 }, videos: { done = $0 })
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(done == nil)
        #if targetEnvironment(simulator)
        .task {
            guard let testClip, done == nil else { return }
            let id = FilmStore.newID()
            do {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: testClip), to: FilmStore.prepare(id))
                await FilmStore.shared.add(id, filmed: Date())
                done = id
            } catch { FilmLog.add("test clip: \(error)") }
        }
        #endif
    }
}

// MARK: - filming

private struct FilmTake: View {
    let close: () -> Void
    let finished: (String) -> Void
    let videos: (String) -> Void
    @StateObject private var camera = FilmCamera()
    @ObservedObject private var store = FilmStore.shared
    @State private var asking = false
    @State private var pinching = false

    var body: some View {
        ZStack {
            FilmPreview(session: camera.session).ignoresSafeArea()
                .gesture(MagnifyGesture()
                    .onChanged { g in
                        if !pinching { pinching = true; camera.pinchBegan() }
                        camera.pinch(g.magnification)
                    }
                    .onEnded { _ in pinching = false })
            VStack {
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom).frame(height: 150)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom).frame(height: 240)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            VStack(spacing: 0) {
                HStack {
                    FilmRound(icon: "xmark", label: filmText("Close", "Fermer"), action: leave)
                    Spacer()
                    if case .filming(let since) = camera.state {
                        TimelineView(.periodic(from: since, by: 1)) { now in
                            Text(FilmClip.clock(now.date.timeIntervalSince(since)))
                                .font(.headline.monospacedDigit()).padding(.horizontal, 14).padding(.vertical, 6)
                                .background(Color(red: 1, green: 0.27, blue: 0.23), in: Capsule())
                        }
                    }
                    Spacer()
                    FilmRound(icon: camera.light ? "bolt.fill" : "bolt.slash.fill", label: filmText("Light", "Lumière")) { camera.toggleLight() }
                        .opacity(camera.hasLight ? 1 : 0)
                }
                Spacer()
                note
                stopButton.padding(.top, 22).padding(.bottom, 14)
            }
            .padding(.horizontal, 18)
        }
        .foregroundStyle(.white)
        .task {
            camera.cutShort = { keep() }
            await camera.start()
        }
        .onDisappear { camera.close() }
        .confirmationDialog(filmText("Throw this video away?", "Jeter cette vidéo ?"), isPresented: $asking, titleVisibility: .visible) {
            Button(filmText("Throw away", "Jeter"), role: .destructive) { drop() }
            Button(filmText("Keep filming", "Continuer de filmer"), role: .cancel) {}
        }
    }

    @ViewBuilder private var note: some View {
        switch camera.state {
        case .denied:
            VStack(spacing: 14) {
                Text(filmText("The camera is off for the Hub.", "La caméra est désactivée pour le Hub."))
                Button(filmText("Open Settings", "Ouvrir Réglages")) {
                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                }.buttonStyle(.borderedProminent)
            }
        case .failed(let why): Text(why).multilineTextAlignment(.center)
        default: Text(filmText("Hold still on what matters", "Reste immobile sur ce qui compte")).font(.subheadline.weight(.medium))
        }
    }

    private var stopButton: some View {
        ZStack {
            Button {
                Task { if await camera.stop() { keep() } }
            } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 4).frame(width: 76, height: 76)
                    RoundedRectangle(cornerRadius: 7).fill(Color(red: 1, green: 0.27, blue: 0.23)).frame(width: 32, height: 32)
                }
            }
            .accessibilityLabel(filmText("Stop", "Arrêter"))
            .opacity(filming ? 1 : 0.35)
            .disabled(!filming)
            if let last = store.clips.first, !filming {      // no camera, or not ready yet: his videos are still there
                HStack { FilmThumb(id: last.id, n: last.pics.first?.n, side: 48).onTapGesture { camera.close(); videos(last.id) }; Spacer() }
            }
        }
    }

    private var filming: Bool { if case .filming = camera.state { return true }; return false }

    private func keep() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        let id = camera.id, at = camera.started
        Task {
            await FilmStore.shared.add(id, filmed: at)
            finished(id)
        }
    }

    private func leave() {
        if case .filming(let since) = camera.state, Date().timeIntervalSince(since) > 3 { asking = true } else { drop() }
    }

    private func drop() {
        Task {
            _ = await camera.stop()
            camera.close()
            FilmStore.shared.discard(camera.id)
            close()
        }
    }
}

// MARK: - done

struct FilmDone: View {
    let id: String
    let close: () -> Void
    let open: (String) -> Void
    @ObservedObject private var store = FilmStore.shared
    @State private var list = false
    @State private var erase = false

    private let ask = URL(string: "https://claude.ai/messages")!
    private var clip: FilmClip? { store.clip(id) }
    private var work: FilmStore.Work? { store.work[id] }
    private var newest: Bool { store.clips.first?.id == id }
    private var sentence: String { newest ? "check my last video" : "check my video \(id)" }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                FilmRound(icon: "xmark", label: filmText("Close", "Fermer"), action: close)
                Spacer()
                Menu {
                    ShareLink(item: FilmStore.video(id)) { Label(filmText("Share the video", "Partager la vidéo"), systemImage: "square.and.arrow.up") }
                    Button { list = true } label: { Label(filmText("My videos", "Mes vidéos"), systemImage: "film.stack") }
                    Button(role: .destructive) { erase = true } label: { Label(filmText("Delete", "Supprimer"), systemImage: "trash") }
                } label: { FilmRound.face("ellipsis") }
                    .accessibilityLabel(filmText("More", "Plus"))
            }
            .padding(.horizontal, 18)
            if let clip {
                ScrollView {
                    head(clip).padding(.top, 14).padding(.bottom, 22)
                    rows(clip)
                }
                .scrollBounceBehavior(.basedOnSize)
                foot(clip)
            } else { Spacer() }
        }
        .foregroundStyle(.white)
        .sheet(isPresented: $list) { FilmList { list = false; open($0) } }
        .confirmationDialog(filmText("Delete this video from your iPhone and your Hub?", "Supprimer cette vidéo de ton iPhone et de ton Hub ?"),
                            isPresented: $erase, titleVisibility: .visible) {
            Button(filmText("Delete", "Supprimer"), role: .destructive) { store.delete(id); close() }
        }
    }

    // MARK: the state, in one mark and one line

    private func head(_ c: FilmClip) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().fill(tint(c).opacity(0.18)).frame(width: 56, height: 56)
                if busy { ProgressView().tint(.white) }
                else { Image(systemName: problem ? "exclamationmark" : "checkmark").font(.title2.weight(.bold)).foregroundStyle(tint(c)) }
            }
            Text(title(c)).font(.title2.bold()).multilineTextAlignment(.center)
            Text("\(c.length)  ·  \(c.pics.count) \(c.pics.count == 1 ? filmText("picture", "photo") : filmText("pictures", "photos"))")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            if let more = more(c) {
                Text(more).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 34)
            }
            if work == .needsWifi {
                Button(filmText("Download now anyway", "Télécharger quand même")) { store.allowCellular() }.buttonStyle(.bordered)
            }
            if case .failed = work { Button(filmText("Try again", "Réessayer")) { store.retry(id) }.buttonStyle(.bordered) }
            if work == nil && c.words == .failed { Button(filmText("Try again", "Réessayer")) { store.retry(id) }.buttonStyle(.bordered) }
        }
        .frame(maxWidth: .infinity)
    }

    private var problem: Bool { if case .failed = work { return true }; return work == .needsWifi }
    private var busy: Bool { work != nil && !problem }
    private func tint(_ c: FilmClip) -> Color {
        busy ? .gray : problem ? Color(red: 1, green: 0.62, blue: 0.04) : Color(red: 0.19, green: 0.82, blue: 0.35)
    }

    private func title(_ c: FilmClip) -> String {
        switch work {
        case .waiting, .looking: return filmText("Choosing the pictures", "Je choisis les photos")
        case .download(let f): return filmText("Getting Whisper, \(Int(f * 100))%", "Téléchargement de Whisper, \(Int(f * 100)) %")
        case .setup: return filmText("Setting up Whisper", "Préparation de Whisper")
        case .writing: return filmText("Writing down your words", "J'écris ce que tu dis")
        case .sending: return filmText("Almost done", "Presque fini")
        case .needsWifi: return filmText("Waiting for Wi-Fi", "En attente du Wi-Fi")
        case .failed: return filmText("Not sent yet", "Pas encore envoyé")
        case nil: return filmText("Ready for Claude", "Prêt pour Claude")
        }
    }

    private func more(_ c: FilmClip) -> String? {
        switch work {
        case .download: return filmText("Only this once, about 630 MB. Keep the Hub open.", "Juste cette fois, environ 630 Mo. Garde le Hub ouvert.")
        case .setup: return filmText("The first time takes a few minutes. Keep the Hub open.", "La première fois prend quelques minutes. Garde le Hub ouvert.")
        case .needsWifi: return filmText("Whisper is a 630 MB download, once. Claude can see the pictures meanwhile, but not your words.",
                                         "Whisper est un téléchargement de 630 Mo, une fois. Claude voit déjà les photos, mais pas tes mots.")
        case .failed(let why): return why + " " + filmText("Your video is safe here.", "Ta vidéo est en sécurité ici.")
        case nil where c.words == .failed: return filmText("Your words couldn't be written down. Claude has the pictures.", "Tes mots n'ont pas pu être écrits. Claude a les photos.")
        case nil where c.words == .none: return filmText("No talking heard, so Claude goes by the pictures.", "Aucune parole entendue, Claude se fie aux photos.")
        default: return nil
        }
    }

    // MARK: words and pictures

    private func rows(_ c: FilmClip) -> some View {
        let used = Set(c.lines.compactMap(\.pic))
        let all = (c.lines.map { FilmRow(t: $0.t, text: $0.text, pic: $0.pic) }
            + c.pics.filter { !used.contains($0.n) }.map { FilmRow(t: $0.t, text: nil, pic: $0.n) }).sorted { $0.t < $1.t }
        return LazyVStack(spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.offset) { i, r in
                HStack(spacing: 13) {
                    FilmThumb(id: c.id, n: r.pic, side: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(FilmClip.clock(r.t)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if let t = r.text { Text(t).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 9)
                .overlay(alignment: .bottom) {
                    if i < all.count - 1 { Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).padding(.leading, 77) }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 22))
        .padding(.horizontal, 16)
        .opacity(all.isEmpty ? 0 : 1)
    }

    private func foot(_ c: FilmClip) -> some View {
        VStack(spacing: 12) {
            Text(filmText("The video stays on this iPhone.\nWords and pictures go to your Hub.", "La vidéo reste sur cet iPhone.\nLes mots et les photos vont dans ton Hub."))
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(action: askClaude) {
                Text(filmText("Ask Claude", "Demander à Claude")).font(.headline).frame(maxWidth: .infinity).frame(height: 50)
                    .background(Color(red: 0.04, green: 0.52, blue: 1), in: Capsule())
            }
            .opacity(askable(c) ? 1 : 0.4)
            .disabled(!askable(c))
            Text(filmText("Copies “\(sentence)”. Paste it and send.", "Copie « \(sentence) ». Colle-le et envoie."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
    }

    /// Everything is on the Hub, or only the words wait for Wi-Fi.
    private func askable(_ c: FilmClip) -> Bool { c.sent && (c.finished || work == .needsWifi) }

    /// No app can write into Claude Duet: the sentence goes on the clipboard and Duet opens (in Safari without the app).
    private func askClaude() {
        UIPasteboard.general.string = sentence
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        UIApplication.shared.open(ask, options: [.universalLinksOnly: true]) { ok in
            if !ok { UIApplication.shared.open(ask) }
        }
    }
}

private struct FilmRow { var t: Double; var text: String?; var pic: Int? }

// MARK: - his videos

private struct FilmList: View {
    let open: (String) -> Void
    @ObservedObject private var store = FilmStore.shared
    @State private var erase: String?

    var body: some View {
        NavigationStack {
            List(store.clips) { c in
                Button { open(c.id) } label: {
                    HStack(spacing: 13) {
                        FilmThumb(id: c.id, n: c.pics.first?.n, side: 54)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.lines.first?.text ?? c.filmed.formatted(date: .abbreviated, time: .shortened)).lineLimit(2).font(.callout.weight(.medium))
                            Text("\(c.filmed.formatted(date: .abbreviated, time: .shortened))  ·  \(c.length)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .foregroundStyle(.white)
                .swipeActions(allowsFullSwipe: false) { Button(filmText("Delete", "Supprimer")) { erase = c.id }.tint(.red) }
            }
            .navigationTitle(filmText("My videos", "Mes vidéos"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .confirmationDialog(filmText("Delete this video from your iPhone and your Hub?", "Supprimer cette vidéo de ton iPhone et de ton Hub ?"),
                            isPresented: Binding(get: { erase != nil }, set: { if !$0 { erase = nil } }), titleVisibility: .visible) {
            Button(filmText("Delete", "Supprimer"), role: .destructive) { if let e = erase { store.delete(e) }; erase = nil }
        }
    }
}

// MARK: - parts

private struct FilmThumb: View {
    let id: String
    let n: Int?
    let side: CGFloat
    @State private var image: UIImage?

    var body: some View {
        RoundedRectangle(cornerRadius: side / 6).fill(Color(white: 0.18))
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: side / 6))
            .opacity(n == nil ? 0 : 1)
            .task(id: "\(id)-\(n ?? 0)") {
                guard let n else { return }
                let url = FilmStore.picture(id, n), px = side * 3
                image = await Task.detached { UIImage(contentsOfFile: url.path)?.preparingThumbnail(of: CGSize(width: px * 1.4, height: px * 1.4)) }.value
            }
    }
}

private struct FilmRound: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Self.face(icon) }.accessibilityLabel(label)
    }

    static func face(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 44, height: 44).background(.black.opacity(0.45), in: Circle())
            .background(.white.opacity(0.14), in: Circle())
    }
}
