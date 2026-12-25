import SwiftUI
import UIKit

// PC Remote, part 5: the screen. Dark and quiet: the PC picture fills it, a thin bar on top
// (screen switch, windows, menu), Claude's request when there is one, and a text bar at the
// bottom that's always easy to hit.

struct RemoteView: View {
    @ObservedObject var router: RemoteRouter
    @StateObject private var model: RemoteModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    let testLink: String?

    init(router: RemoteRouter, testLink: String? = nil) {
        self.router = router
        self.testLink = testLink
        _model = StateObject(wrappedValue: RemoteModel(test: testLink != nil))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.phase {
            case .ready:
                RemoteMain(model: model, close: close)
            case .locked:
                RemoteMessage(icon: "lock.fill", title: "PC Remote is locked",
                              text: "Unlock with Face ID to see and control your PC.",
                              button: "Unlock", action: { Task { await model.start(router: router) } }, close: close)
            case .unpaired:
                RemoteMessage(icon: "desktopcomputer", title: "Pair this iPhone with your PC",
                              text: "At your PC, ask Claude to pair PC Remote. A code shows on the PC's screen: scan it here and you're set. (Paired before? PC Remote has new encryption, so it needs this one more time.)",
                              button: "Scan the code", action: { scanning = true }, close: close)
            case .pairing:
                RemoteMessage(icon: "link", title: "Pairing with your PC…", text: "", button: nil, action: {},
                              close: close, busy: true)
            case .connecting:
                RemoteMessage(icon: "desktopcomputer", title: "Connecting to \(model.pcName)…", text: "", button: nil,
                              action: {}, close: close, busy: true)
            case .failed(let why):
                RemoteMessage(icon: "exclamationmark.triangle.fill", title: "Can't reach your PC", text: why,
                              button: "Try again", action: { Task { await model.retry() } }, close: close,
                              second: ("Scan a new code", { scanning = true }))
            }
        }
        .sheet(isPresented: $scanning) {
            RemoteScan { link in
                scanning = false
                Task { if await model.pair(link) { await model.connect() } }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            AppDelegate.allowLandscape(true)
            if let l = testLink {
                await model.runSelfTest(link: l)
            } else {
                await model.start(router: router)
            }
        }
        .onDisappear {
            model.close()
            AppDelegate.allowLandscape(false)
        }
        .onChange(of: scenePhase) { _, s in model.scene(s) }
        .onChange(of: router.pendingRequest) { _, id in
            guard let id else { return }
            router.pendingRequest = nil
            model.focusedRequest = id
            Task {
                await model.refreshState()
                if let r = model.requests.first(where: { $0.id == id }) { model.goTo(r) }
            }
        }
    }

    private func close() {
        model.close()
        router.show = false
        dismiss()
    }
}

// MARK: - the remote itself

private struct RemoteMain: View {
    @ObservedObject var model: RemoteModel
    let close: () -> Void

    @State private var text = ""
    @State private var secure = false
    @AppStorage("remote.enter") private var enterAfter = false
    @State private var showKeys = false
    @State private var liveKeys = false
    @State private var showWindows = false
    @State private var requestOpen = true
    @State private var cantNote = ""
    @State private var askCant = false
    @State private var askDone = false
    @State private var secretsFor: Set<String> = []
    @State private var seenRequest: String?
    @FocusState private var fieldFocused: Bool
    @State private var unlockPin = ""
    @FocusState private var pinFocused: Bool
    @State private var coverTop: CGFloat = 0
    @State private var coverBottom: CGFloat = 0

    /// The picture fits and pans between the top bars and the bottom bars (or the keyboard).
    private func publishFree() {
        guard coverBottom > coverTop + 40 else { return }
        let r = CGRect(x: 0, y: coverTop + 6, width: 10_000, height: coverBottom - coverTop - 12)
        if model.freeArea != r { model.freeArea = r }
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            ZStack {
                RemoteSurface(model: model)
                    .ignoresSafeArea()
                RemoteKeyInput(active: $liveKeys, onText: { model.liveKey($0) },
                               onDelete: { model.keys("backspace") })
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        topBar
                        if model.pcLocked { lockedCard }
                        else if !model.frontAdmin.isEmpty { adminCard }
                        if let r = model.openRequest { requestCard(r) }
                        if let t = model.toast { toastView(t) }
                    }
                    .background(GeometryReader { g in
                        Color.clear.preference(key: CoverTop.self, value: g.frame(in: .global).maxY)
                    })
                    Spacer(minLength: 0)
                    VStack(spacing: 8) {
                        if showKeys { keyRow }
                        toolRow(wide: wide)
                        inputBar(wide: wide)
                    }
                    .background(GeometryReader { g in
                        Color.clear.preference(key: CoverBottom.self, value: g.frame(in: .global).minY)
                    })
                    // Swipe down on the bottom bars: hide the keyboard.
                    .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { v in
                        if v.translation.height > 30, abs(v.translation.height) > abs(v.translation.width) { hideKeyboard() }
                    })
                }
                .padding(.horizontal, wide ? 12 : 10)
                .padding(.bottom, 6)
                .onPreferenceChange(CoverTop.self) { coverTop = $0; publishFree() }
                .onPreferenceChange(CoverBottom.self) { coverBottom = $0; publishFree() }
            }
            .statusBarHidden(wide)
            .persistentSystemOverlays(wide ? .hidden : .automatic)
        }
        .sheet(isPresented: $model.showFiles) {
            RemoteFilesSheet(store: model.files) { model.showFiles = false }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showWindows) {
            RemoteWindows(model: model) { showWindows = false }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: model.openRequest?.id) { _, id in
            guard let id, id != seenRequest, let r = model.openRequest else { return }
            seenRequest = id
            requestOpen = true
            if r.wantsSecret { secure = true; enterAfter = true }
        }
        .onAppear {
            if let r = model.openRequest, r.wantsSecret { secure = true; enterAfter = true }
            seenRequest = model.openRequest?.id
        }
    }

    // Top: close, PC name, Claude's state, window picker, screen switch, menu.
    private var topBar: some View {
        HStack(spacing: 8) {
            barButton("xmark", label: "Close") { close() }
            HStack(spacing: 6) {
                Circle().fill(model.online ? Color.green : Color.orange).frame(width: 7, height: 7)
                Text(model.pcName).font(.subheadline.weight(.semibold)).lineLimit(1)
                if model.claudeLocked {
                    Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel("Claude is locked out")
                }
                if model.soundOn {
                    Button { model.setSound(false) } label: {
                        Image(systemName: "speaker.wave.2.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("PC sound on. Tap to turn it off")
                }
            }
            .padding(.horizontal, 10).frame(height: 36)
            .background(.ultraThinMaterial, in: Capsule())
            Spacer(minLength: 4)
            if model.zoomed {
                barButton("arrow.down.right.and.arrow.up.left", label: "Normal size") { model.zoomReset.send() }
            } else {
                barButton("arrow.up.left.and.arrow.down.right", label: "Zoom to fill") { model.zoomFill.send() }
            }
            barButton("folder", label: "Files") { model.showFiles = true }
            barButton("macwindow.on.rectangle", label: "Windows") { showWindows = true }
            screenSwitch
            menu
        }
    }

    /// One tap: screen 1 ⇄ screen 2. Showing a single window: tap to go back to its screen.
    private var screenSwitch: some View {
        Button {
            model.switchScreen()
        } label: {
            Group {
                if case .window(let h) = model.target {
                    HStack(spacing: 5) {
                        Text(model.windows.first { $0.id == h }?.app ?? "Window").lineLimit(1)
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12)
                } else {
                    HStack(spacing: 0) {
                        ForEach(model.monitors.isEmpty ? [RMonitor(id: 1, rect: .zero)] : model.monitors) { m in
                            Text("\(m.id)")
                                .font(.footnote.weight(.bold).monospacedDigit())
                                .frame(width: 30, height: 28)
                                .background(m.id == model.currentMonitor ? Color.white.opacity(0.9) : .clear, in: Capsule())
                                .foregroundStyle(m.id == model.currentMonitor ? Color.black : Color.white.opacity(0.7))
                        }
                    }
                    .padding(4)
                }
            }
            .frame(height: 36)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Switch screen")
    }

    /// Its own view, redrawn only when what it shows changes: rebuilding an open SwiftUI menu
    /// sends it back to the top, so status and picture updates mustn't touch it.
    private var menu: some View {
        RemoteMenu(model: model, mode: model.mode, soundOn: model.soundOn, diffOn: model.diffOn,
                   claudeLocked: model.claudeLocked, wallpaperPaused: model.wallpaperPaused)
            .equatable()
    }

    // An admin app is in front at the PC: Windows won't take clicks or keys from a normal app like PC Remote.
    private var adminCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.shield").font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.frontAdmin == "An admin window" ? "An admin window is in front" : "\(model.frontAdmin) is running as admin")
                    .font(.subheadline.weight(.semibold))
                Text("Windows blocks clicks and typing from here while it's in front. Switch away to use the PC; it stays open behind until it's closed at the PC.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { model.awayFromAdmin() } label: {
                Text("Switch away").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).frame(height: 34)
                    .background(Color("Accent"), in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .frame(maxWidth: 560, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // Windows is on its lock screen. With the unlock helper on the PC, your PIN unlocks it from here.
    private var lockedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.desktopcomputer").font(.system(size: 17, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Your PC is locked").font(.subheadline.weight(.semibold))
                    Text(model.unlockReady
                         ? "Type your Windows PIN or password to unlock it."
                         : "The unlock helper isn't installed on the PC, so it has to be unlocked there.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if model.unlockReady {
                HStack(spacing: 8) {
                    SecureField("PIN or password", text: $unlockPin)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($pinFocused)
                        .submitLabel(.go)
                        .onSubmit(unlockNow)
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Button(action: unlockNow) {
                        Group {
                            if model.unlocking { ProgressView().tint(.white) }
                            else { Text("Unlock").font(.subheadline.weight(.semibold)) }
                        }
                        .frame(width: 84, height: 40)
                        .background(Color("Accent"), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(unlockPin.isEmpty || model.unlocking)
                    .opacity(unlockPin.isEmpty && !model.unlocking ? 0.5 : 1)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 560, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func unlockNow() {
        guard !unlockPin.isEmpty else { return }
        let pin = unlockPin
        unlockPin = ""
        pinFocused = false
        model.unlockPC(pin)
    }

    // Claude's request: what to do, where, and Done or Can't.
    private func requestCard(_ r: RRequest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy) { requestOpen.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: r.icon).font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color("Accent"))
                        .frame(width: 30, height: 30)
                        .background(Color("Accent").opacity(0.18), in: Circle())
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Claude needs you").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        Text(r.title).font(.subheadline.weight(.semibold)).lineLimit(requestOpen ? 3 : 1)
                    }
                    Spacer(minLength: 0)
                    if model.requests.count > 1 {
                        Text("\(model.requests.count)").font(.caption.weight(.bold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.white.opacity(0.15), in: Capsule())
                    }
                    Image(systemName: requestOpen ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            if requestOpen {
                if !r.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(r.steps.enumerated()), id: \.offset) { i, s in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(i + 1)").font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.secondary).frame(width: 14)
                                Text(s).font(.footnote).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if !r.window.isEmpty {
                    Label(r.window, systemImage: "macwindow").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    if r.hwnd != 0 {
                        pill("Go to window", systemImage: "scope") { model.goTo(r) }
                    }
                    if model.requests.count > 1 {
                        pill("Next", systemImage: "arrow.right") {
                            let i = model.requests.firstIndex(of: r) ?? 0
                            model.focusedRequest = model.requests[(i + 1) % model.requests.count].id
                        }
                    }
                    Spacer(minLength: 0)
                    pill("Can't", systemImage: nil) { cantNote = ""; askCant = true }
                    Button {
                        if secretsFor.contains(r.id) { askDone = true } else { model.finish(r, done: true) }
                    } label: {
                        Text("Done").font(.footnote.weight(.semibold)).padding(.horizontal, 16).frame(height: 32)
                            .background(Color("Accent"), in: Capsule()).foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .alert("What's in the way?", isPresented: $askCant) {
            TextField("Optional, for Claude", text: $cantNote)
            Button("Tell Claude") { model.finish(r, done: false, note: cantNote) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Claude gets your note and finds another way.")
        }
        .confirmationDialog("You typed a secret in this window. Can Claude see the window again now?",
                            isPresented: $askDone, titleVisibility: .visible) {
            Button("Yes, Claude can look now") { model.finish(r, done: true, letClaudeSee: true) }
            Button("Keep it hidden for 10 minutes") { model.finish(r, done: true) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func toastView(_ t: String) -> some View {
        Text(t).font(.footnote.weight(.medium)).multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .transition(.opacity)
    }

    // Small tools above the text bar.
    private func toolRow(wide: Bool) -> some View {
        HStack(spacing: 8) {
            toggleButton("cursorarrow.click.2", label: "Right-click next tap", on: model.rightArmed) {
                model.rightArmed.toggle()
                model.haptic(.light)
            }
            toggleButton("command", label: "Keys", on: showKeys) { withAnimation(.snappy) { showKeys.toggle() } }
            toggleButton("keyboard", label: "Live keys", on: liveKeys) {
                fieldFocused = false
                liveKeys.toggle()
            }
            barButton("cursorarrow.rays", label: "Find the pointer") { model.findPointer() }
            toggleButton("moon.fill", label: "Screens dark", on: model.screensDark) { model.setDark(!model.screensDark) }
            if fieldFocused || liveKeys {
                barButton("keyboard.chevron.compact.down", label: "Hide the keyboard") { hideKeyboard() }
            } else {
                barButton(wide ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate",
                          label: wide ? "Portrait" : "Landscape") {
                    model.haptic(.light)
                    AppDelegate.force(landscape: !wide)
                }
            }
            Spacer(minLength: 0)
            barButton("doc.on.doc", label: "Copy from PC") { model.copyFromPC() }
            PasteButton(payloadType: String.self) { strings in
                let t = strings.joined(separator: "\n")
                Task { @MainActor in model.pasteToPC(t) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .tint(Color.white.opacity(0.18))
            .accessibilityLabel("Paste to PC")
        }
    }

    private var keyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(["ctrl", "alt", "shift", "win"], id: \.self) { k in
                    keyCap(k == "win" ? "Win" : k.capitalized, held: model.held.contains(k)) { model.toggleHeld(k) }
                }
                divider
                keyCap("Esc") { model.keys("esc") }
                keyCap("Tab") { model.keys("tab") }
                keyCap("Enter") { model.keys("enter") }
                keyCap("⌫") { model.keys("backspace") }
                keyCap("Del") { model.keys("delete") }
                divider
                keyCap("←") { model.keys("left") }
                keyCap("↑") { model.keys("up") }
                keyCap("↓") { model.keys("down") }
                keyCap("→") { model.keys("right") }
                keyCap("Home") { model.keys("home") }
                keyCap("End") { model.keys("end") }
                keyCap("PgUp") { model.keys("pageup") }
                keyCap("PgDn") { model.keys("pagedown") }
                divider
                keyCap("Copy") { model.keys("ctrl+c") }
                keyCap("Paste") { model.keys("ctrl+v") }
                keyCap("All") { model.keys("ctrl+a") }
                keyCap("Undo") { model.keys("ctrl+z") }
                keyCap("Alt+Tab") { model.keys("alt+tab") }
                keyCap("Close tab") { model.keys("ctrl+w") }
                keyCap("F5") { model.keys("f5") }
                keyCap("Ctrl+C stop") { model.keys("ctrl+c") }
            }
            .padding(.horizontal, 2)
        }
        .frame(height: 38)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1, height: 20)
    }

    // The text bar: tall and wide, so it's always easy to hit.
    private func inputBar(wide: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                secure.toggle()
                model.haptic(.light)
            } label: {
                Image(systemName: secure ? "lock.fill" : "lock.open")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(secure ? Color("Accent") : .secondary)
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel(secure ? "Secret mode on" : "Secret mode off")
            Group {
                if secure {
                    SecureField("Password, token or key", text: $text)
                        .textContentType(.password)
                } else {
                    TextField("Type on the PC", text: $text)
                        .textContentType(.oneTimeCode)
                }
            }
            .font(.body)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.send)
            .focused($fieldFocused)
            .onSubmit(send)
            .frame(maxWidth: .infinity, minHeight: 34)
            Button {
                enterAfter.toggle()
                model.haptic(.light)
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(enterAfter ? Color.white : Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(enterAfter ? Color.white.opacity(0.18) : .clear, in: Circle())
            }
            .accessibilityLabel(enterAfter ? "Press Enter after: on" : "Press Enter after: off")
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 34, height: 34)
                    .background(text.isEmpty ? Color.white.opacity(0.15) : Color("Accent"), in: Circle())
                    .foregroundStyle(.white)
            }
            .disabled(text.isEmpty && !enterAfter)
            .accessibilityLabel("Send to PC")
        }
        .padding(.leading, 4).padding(.trailing, 6).padding(.vertical, 6)
        .frame(maxWidth: wide ? 760 : .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { fieldFocused = true }
    }

    private func hideKeyboard() {
        fieldFocused = false
        liveKeys = false
    }

    private func send() {
        let t = text
        guard !t.isEmpty || enterAfter else { return }
        if secure, let r = model.openRequest { secretsFor.insert(r.id) }
        model.type(t, enter: enterAfter, secret: secure)
        text = ""
        if !secure { fieldFocused = true }
    }

    // MARK: - small pieces

    private func barButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func toggleButton(_ icon: String, label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .foregroundStyle(on ? Color.black : Color.white)
                .background(on ? AnyShapeStyle(Color.white) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func pill(_ title: String, systemImage: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let s = systemImage { Image(systemName: s) }
                Text(title)
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 12).frame(height: 32)
            .background(Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func keyCap(_ t: String, held: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.footnote.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, 12).frame(height: 34)
                .foregroundStyle(held ? Color.black : Color.white)
                .background(held ? AnyShapeStyle(Color.white) : AnyShapeStyle(.ultraThinMaterial),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - window picker

private struct RemoteWindows: View {
    @ObservedObject var model: RemoteModel
    let done: () -> Void

    var body: some View {
        NavigationStack {
            List {
                let waiting = model.windows.filter { w in model.requests.contains { $0.hwnd == w.id } }
                if !waiting.isEmpty {
                    Section("Claude is waiting here") { ForEach(waiting) { row($0) } }
                }
                ForEach(model.monitors) { m in
                    let ws = model.windows.filter { !$0.minimized && model.monitorOf($0) == m.id }
                    if !ws.isEmpty {
                        Section(model.monitors.count > 1 ? "Screen \(m.id)" : "Open") { ForEach(ws) { row($0) } }
                    }
                }
                let mins = model.windows.filter(\.minimized)
                if !mins.isEmpty {
                    Section("Minimized") { ForEach(mins) { row($0) } }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Windows")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: done) }
            }
            .refreshable { await model.refreshState() }
        }
        .task { await model.refreshState() }
    }

    private func row(_ w: RWindow) -> some View {
        Button {
            model.focus(w)
            done()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: Self.icon(w))
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(w.app).font(.subheadline.weight(.semibold))
                    Text(w.title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if w.front { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Color("Accent")) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing) {
            Button("Minimize") { model.windowAction(w, "minimize") }.tint(.gray)
            Button("Maximize") { model.windowAction(w, "maximize") }.tint(.blue)
        }
        .contextMenu {
            Button("Bring to front, keep the whole screen", systemImage: "rectangle.inset.filled") {
                model.focus(w, view: false)
                model.show(monitor: model.monitorOf(w))
                done()
            }
            Button("Maximize", systemImage: "arrow.up.left.and.arrow.down.right") { model.windowAction(w, "maximize") }
            Button("Restore", systemImage: "rectangle") { model.windowAction(w, "restore") }
            Button("Minimize", systemImage: "minus") { model.windowAction(w, "minimize") }
        }
    }

    static func icon(_ w: RWindow) -> String {
        switch w.proc.lowercased() {
        case "chrome.exe", "msedge.exe", "firefox.exe": return "globe"
        case "windowsterminal.exe", "powershell.exe", "pwsh.exe", "cmd.exe", "conhost.exe": return "terminal"
        case "code.exe": return "chevron.left.forwardslash.chevron.right"
        case "explorer.exe": return "folder"
        case "discord.exe": return "bubble.left.and.bubble.right"
        case "spotify.exe": return "music.note"
        case "steam.exe", "steamwebhelper.exe": return "gamecontroller"
        case "bambu-studio.exe": return "cube"
        case "claude.exe": return "sparkle"
        case "1password.exe", "bitwarden.exe": return "key"
        case "outlook.exe", "olk.exe": return "envelope"
        case "taskmgr.exe": return "list.bullet.rectangle"
        case "systemsettings.exe": return "gearshape"
        default: return "macwindow"
        }
    }
}

// MARK: - full-screen messages (locked, not paired, connecting, error)

private struct RemoteMessage: View {
    let icon: String, title: String, text: String
    let button: String?
    let action: () -> Void
    let close: () -> Void
    var busy = false
    var second: (title: String, action: () -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                        .frame(width: 36, height: 36).background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 8)
            Spacer()
            VStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 34, weight: .medium)).foregroundStyle(Color("Accent"))
                Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                if !text.isEmpty {
                    Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if busy { ProgressView().padding(.top, 4) }
                if let b = button {
                    Button(b, action: action)
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 28).frame(height: 46)
                        .background(Color("Accent"), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(.top, 6)
                }
                if let second {
                    Button(second.title, action: second.action).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 360)
            .padding(.horizontal, 28)
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                Text("End-to-end encrypted between this iPhone and your PC")
            }
            .font(.caption2).foregroundStyle(.tertiary)
            .padding(.bottom, 14)
        }
    }
}


private struct CoverTop: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct CoverBottom: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

// MARK: - the … menu

/// The … menu. Not observing the model on purpose: it redraws only when one of the values below changes
/// (see .equatable() where it's used), so a new frame or status while it's open can't scroll it back up.
private struct RemoteMenu: View, Equatable {
    let model: RemoteModel
    let mode: RemoteModel.Mode
    let soundOn: Bool
    let diffOn: Bool
    let claudeLocked: Bool
    let wallpaperPaused: Bool

    nonisolated static func == (a: RemoteMenu, b: RemoteMenu) -> Bool {
        a.model === b.model && a.mode == b.mode && a.soundOn == b.soundOn && a.diffOn == b.diffOn
            && a.claudeLocked == b.claudeLocked && a.wallpaperPaused == b.wallpaperPaused
    }

    var body: some View {
        Menu {
            Picker("Touch", selection: Binding(get: { mode }, set: { model.mode = $0 })) {
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(RemoteModel.Mode.trackpad)
                Label("Tap where you click", systemImage: "hand.tap").tag(RemoteModel.Mode.direct)
            }
            Section {
                Toggle(isOn: Binding(get: { soundOn }, set: { model.setSound($0) })) {
                    Label("PC sound", systemImage: "speaker.wave.2")
                }
                Toggle(isOn: Binding(get: { diffOn }, set: { model.diffOn = $0 })) {
                    Label("Send only what changes", systemImage: "square.grid.3x3.topleft.filled")
                }
            }
            Section {
                Button(claudeLocked ? "Let Claude use the PC" : "Lock Claude out of the PC",
                       systemImage: claudeLocked ? "lock.open" : "lock") {
                    model.setClaudeLocked(!claudeLocked)
                }
            }
            Section {
                Button(wallpaperPaused ? "Play the wallpaper" : "Pause the wallpaper",
                       systemImage: wallpaperPaused ? "play.rectangle" : "pause.rectangle") {
                    model.setWallpaper(paused: !wallpaperPaused)
                }
            }
            Section("Power") {
                Button("Lock the PC (Win+L)", systemImage: "lock.desktopcomputer") { model.keys("win+l") }
                Button("Show the desktop (Win+D)", systemImage: "rectangle.on.rectangle") { model.keys("win+d") }
            }
            Section {
                Button("Forget this iPhone", systemImage: "iphone.slash", role: .destructive) {
                    Task { await model.forget() }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
        }
        .tint(.white)
        .accessibilityLabel("More")
    }
}
