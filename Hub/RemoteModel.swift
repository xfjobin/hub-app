import Combine
import LocalAuthentication
import SwiftUI
import UIKit

// PC Remote, part 2: what the screen shows and every action Xavier takes, talking to RemoteClient.

struct RWindow: Identifiable, Hashable {
    let id: Int          // hwnd
    let title: String, app: String, proc: String
    let rect: CGRect
    let minimized: Bool, front: Bool

    init?(_ d: [String: Any]) {
        guard let h = (d["hwnd"] as? NSNumber)?.intValue else { return nil }
        id = h
        title = d["title"] as? String ?? ""
        proc = d["proc"] as? String ?? ""
        app = (d["app"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? proc.replacingOccurrences(of: ".exe", with: "")
        rect = RemoteModel.rect(d["rect"]) ?? .zero
        minimized = d["min"] as? Bool ?? false
        front = d["front"] as? Bool ?? false
    }
}

struct RMonitor: Identifiable, Hashable {
    let id: Int          // 1, 2 … (1 is the main screen)
    let rect: CGRect
}

struct RRequest: Identifiable, Hashable {
    let id: String, title: String, kind: String, window: String, app: String
    let steps: [String]
    let hwnd: Int
    let created: Date

    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String else { return nil }
        self.id = id
        title = d["title"] as? String ?? "Claude needs you"
        kind = d["kind"] as? String ?? "other"
        window = d["window"] as? String ?? ""
        app = d["app"] as? String ?? ""
        steps = d["steps"] as? [String] ?? []
        hwnd = (d["hwnd"] as? NSNumber)?.intValue ?? 0
        created = Date(timeIntervalSince1970: (d["created"] as? NSNumber)?.doubleValue ?? 0)
    }

    var icon: String {
        switch kind {
        case "type_secret": return "key.fill"
        case "sign_in": return "person.badge.key.fill"
        case "approve": return "checkmark.shield.fill"
        case "check": return "eye.fill"
        default: return "hand.point.up.left.fill"
        }
    }

    var wantsSecret: Bool { kind == "type_secret" || kind == "sign_in" }
}

/// One picture of the PC: `box` is the part of the desktop it shows, in real screen pixels.
struct RemoteFrame {
    let image: UIImage
    let box: CGRect
    let target: CGRect
    let cursor: CGPoint
    let detail: Bool     // a sharper picture of only part of the target (when zoomed in)
}

enum RemoteTarget: Equatable {
    case monitor(Int)
    case window(Int)
}

/// Opens PC Remote from a link (xavierhub://remote), Siri, or the Hub page. No link can pair it: that takes
/// the code on the PC's screen, scanned here (RemoteScan.swift).
@MainActor
final class RemoteRouter: ObservableObject {
    static let shared = RemoteRouter()
    @Published var show = false
    @Published var pendingRequest: String?

    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "xavierhub" else { return false }
        switch url.host?.lowercased() {
        case "remote":
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            pendingRequest = q.first { $0.name == "r" }?.value
            show = true
        default:
            return false
        }
        return true
    }

    func open() { show = true }
}

@MainActor
final class RemoteModel: ObservableObject {
    enum Phase: Equatable { case locked, unpaired, pairing, connecting, ready, failed(String) }
    enum Mode: String { case trackpad, direct }

    @Published var phase: Phase = .locked
    @Published var pcName = "PC"
    @Published var windows: [RWindow] = []
    @Published var monitors: [RMonitor] = []
    @Published var requests: [RRequest] = []
    @Published var claudeLocked = false
    @Published var claudeControl = false
    @Published var hiddenCount = 0
    @Published var target: RemoteTarget = .monitor(1)
    @Published var online = true
    @Published var toast: String?
    @Published var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: "remote.mode") ?? "") ?? .trackpad {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "remote.mode") }
    }
    @Published var rightArmed = false      // the next tap is a right-click
    @Published var held: Set<String> = []  // sticky ctrl / alt / shift / win for the next key or click
    @Published var focusedRequest: String?

    /// Pictures for the surface (not @Published: 5–8 a second would redraw all of SwiftUI).
    let frames = PassthroughSubject<RemoteFrame, Never>()
    private(set) var lastFrame: RemoteFrame?
    /// Where the PC's mouse pointer is, in screen pixels (moved right away by trackpad drags).
    let cursor = CurrentValueSubject<CGPoint, Never>(.zero)
    /// The part of the screen the surface shows when zoomed in (nil at normal size).
    var visibleRegion: (() -> CGRect?)?
    /// Asks the surface to go back to normal size.
    let zoomReset = PassthroughSubject<Void, Never>()
    let zoomFill = PassthroughSubject<Void, Never>()
    let showPointer = PassthroughSubject<Void, Never>()
    @Published var wallpaperPaused = false
    /// Screens dark: both monitors look off at the PC while the picture here stays normal.
    @Published var screensDark = false
    /// Space the bars and the keyboard cover on the surface, so the picture fits and pans in the rest.
    @Published var freeArea: CGRect?   // window points: between the top bars and the bottom bars/keyboard
    @Published var zoomed = false
    /// Windows is on the lock screen.
    @Published var pcLocked = false
    /// The unlock helper is installed on the PC, so the lock screen can take your PIN from here.
    @Published var unlockReady = false
    @Published var unlocking = false
    /// An app running as admin is in front at the PC (Task Manager, an installer...): Windows drops every
    /// click and key from here, though the pointer still moves. Its name, or "".
    @Published var frontAdmin = ""
    /// PC sound plays on this phone.
    @Published var soundOn = false
    /// Send only the parts of the screen that changed (same quality, less data). Off: whole pictures, like before.
    @Published var diffOn: Bool = UserDefaults.standard.object(forKey: "remote.diff") as? Bool ?? true {
        didSet { UserDefaults.standard.set(diffOn, forKey: "remote.diff"); bases = [] }
    }
    @Published var showFiles = false
    lazy var files = RemoteFileStore(model: self)
    private let sound = RemotePCSound()
    private var soundLoop: Task<Void, Never>?
    /// Pictures this phone still has, by the PC's number for them (newest last), for changed-parts pictures.
    private var bases: [(seq: Int, image: UIImage)] = []
    var diffStats = (full: 0, tiles: 0, same: 0)

    private(set) var client: RemoteClient?
    private var pairing: RemotePairing?    // also in the Keychain (the unsigned simulator build can't use it)
    private var loop: Task<Void, Never>?
    private var lastInput = Date.distantPast
    private var lastState = Date.distantPast
    private var tick = 0
    private var active = true
    private var unlockedAt: Date?
    private var backgroundAt: Date?
    let testMode: Bool

    init(test: Bool = false) {
        testMode = test
        pairing = RemoteVault.load()
        if let p = pairing { pcName = p.pcName }
    }

    nonisolated static func rect(_ v: Any?) -> CGRect? {
        guard let a = v as? [NSNumber], a.count == 4 else { return nil }
        let l = a[0].doubleValue, t = a[1].doubleValue
        return CGRect(x: l, y: t, width: a[2].doubleValue - l, height: a[3].doubleValue - t)
    }

    var isPaired: Bool { pairing != nil }
    var openRequest: RRequest? {
        if let id = focusedRequest, let r = requests.first(where: { $0.id == id }) { return r }
        return requests.last
    }

    var currentMonitor: Int {
        if case .monitor(let n) = target { return n }
        return 1
    }

    // MARK: - opening, Face ID, pairing

    func start(router: RemoteRouter) async {
        if testMode { unlockedAt = Date() }
        if unlockedAt == nil || phase == .locked {
            guard await unlock() else { phase = .locked; return }
        }
        if let r = router.pendingRequest {
            focusedRequest = r
            router.pendingRequest = nil
        }
        await connect()
    }

    func unlock() async -> Bool {
        if testMode { return true }
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use passcode"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            unlockedAt = Date()   // no Face ID and no passcode on this phone: nothing to ask
            return true
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Open PC Remote")
            if ok { unlockedAt = Date(); phase = .connecting }
            return ok
        } catch {
            return false
        }
    }

    @discardableResult
    func pair(_ link: PairLink) async -> Bool {
        phase = .pairing
        do {
            let p = try await RemoteClient.pair(link)
            pairing = p
            pcName = p.pcName
            client = nil
            if RemoteVault.save(p) || testMode {
                show("Paired with \(p.pcName)")
            } else {
                show("Paired, but this iPhone couldn't save it: you'll need a new code next time")
            }
            testLog("remote paired")
            return true
        } catch {
            phase = .failed(error.localizedDescription)
            testLog("remote pair error \(error.localizedDescription)")
            return false
        }
    }

    func connect() async {
        if case .failed = phase, !isPaired { return }
        guard let p = pairing else { phase = .unpaired; return }
        do {
            if client == nil || client?.pairing != p { client = try RemoteClient(p) }
            phase = .connecting
            let r = try await client!.call("hello")
            pcName = r.dict["pc"] as? String ?? pcName
            apply(r.dict)
            phase = .ready
            update(\.online, true)
            if let id = focusedRequest, let req = requests.first(where: { $0.id == id }) {
                goTo(req)
            } else if let req = requests.last, target == .monitor(1) {
                goTo(req)
            }
            startLoop()
        } catch RemoteError.refused {
            // The pairing stays saved: a refusal isn't sealed, so anything in between could have sent it.
            phase = .failed(RemoteError.refused.localizedDescription)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// "Try again" on the error screen.
    func retry() async {
        guard isPaired else { phase = .unpaired; return }
        await connect()
    }

    func forget() async {
        if let c = client { _ = try? await c.call("unpair", timeout: 5) }
        RemoteVault.save(nil)
        pairing = nil
        client = nil
        stopLoop()
        phase = .unpaired
    }

    // MARK: - app going to background and back

    func scene(_ s: ScenePhase) {
        switch s {
        case .active:
            active = true
            if let t = backgroundAt, Date().timeIntervalSince(t) > 300, !testMode {
                unlockedAt = nil
                phase = .locked
                stopLoop()
            } else if phase == .ready {
                startLoop()
            }
            backgroundAt = nil
        case .background:
            active = false
            backgroundAt = Date()
            stopLoop()
            if soundOn { setSound(false, quiet: true) }
        default:
            break
        }
    }

    func close() {
        stopLoop()
        if soundOn { setSound(false, quiet: true) }
    }

    // MARK: - picture loop

    func startLoop() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let busy = Date().timeIntervalSince(self.lastInput) < 4
                await self.fetchFrame()
                if Date().timeIntervalSince(self.lastState) > (busy ? 2.5 : 4) { await self.refreshState() }
                let wait: Double = !self.online ? 2 : busy ? 0.12 : 0.8
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stopLoop() {
        loop?.cancel()
        loop = nil
    }

    private func frameArgs() -> [String: Any] {
        var a: [String: Any] = ["q": 55, "max_w": 1600, "max_h": 1600]
        switch target {
        case .monitor(let n): a["monitor"] = n
        case .window(let h): a["hwnd"] = h
        }
        return a
    }

    func fetchFrame() async {
        guard let c = client else { return }
        tick += 1
        var args = frameArgs()
        // Zoomed in: most pictures are a sharp one of only the part on screen, every 4th the whole target.
        var detail = false
        if let r = visibleRegion?(), tick % 4 != 0 {
            args["region"] = [Int(r.minX), Int(r.minY), Int(r.maxX), Int(r.maxY)]
            args["q"] = 70
            detail = true
        }
        if diffOn {
            args["diff"] = true
            args["have"] = bases.map(\.seq)
        }
        do {
            let r = try await c.call("frame", args, timeout: 8)
            update(\.online, true)
            guard let img = picture(r), let box = Self.rect(r.dict["box"]) else { return }
            let target = Self.rect(r.dict["target"]) ?? box
            var cur = cursor.value
            if let cp = r.dict["cursor"] as? [NSNumber], cp.count == 2, Date().timeIntervalSince(lastInput) > 0.6 {
                cur = CGPoint(x: cp[0].doubleValue, y: cp[1].doubleValue)
                cursor.send(cur)
            }
            let f = RemoteFrame(image: img, box: box, target: target, cursor: cur, detail: detail && box != target)
            lastFrame = f
            frames.send(f)
            if case .window = self.target, box.width < 8 { self.target = .monitor(currentMonitor) }
        } catch RemoteError.refused {
            stopLoop()
            phase = .failed(RemoteError.refused.localizedDescription)
        } catch {
            update(\.online, false)
        }
    }

    /// The picture in a frame reply: a whole JPEG, or the changed tiles drawn over a picture this phone has.
    private func picture(_ r: RemoteReply) -> UIImage? {
        let d = r.dict
        guard let seq = (d["seq"] as? NSNumber)?.intValue else {
            return UIImage(data: r.blob)    // an older PC: whole pictures only
        }
        var out: UIImage?
        if let b = (d["base"] as? NSNumber)?.intValue, let base = bases.first(where: { $0.seq == b })?.image {
            if d["same"] as? Bool == true {
                out = base
                diffStats.same += 1
            } else if let tiles = d["tiles"] as? [[NSNumber]], let atlas = UIImage(data: r.blob)?.cgImage {
                out = Self.compose(base, atlas: atlas, tiles: tiles, cols: (d["cols"] as? NSNumber)?.intValue ?? 16,
                                   tile: (d["tile"] as? NSNumber)?.intValue ?? 64)
                diffStats.tiles += 1
            }
        } else if let img = UIImage(data: r.blob) {
            out = img
            diffStats.full += 1
        }
        guard let out else { bases = []; return nil }
        bases.removeAll { $0.seq == seq }
        bases.append((seq, out))
        if bases.count > 5 { bases.removeFirst(bases.count - 5) }
        return out
    }

    nonisolated static func compose(_ base: UIImage, atlas: CGImage, tiles: [[NSNumber]], cols: Int, tile: Int) -> UIImage? {
        guard let b = base.cgImage else { return nil }
        let w = b.width, h = b.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(b, in: CGRect(x: 0, y: 0, width: w, height: h))
        for (i, t) in tiles.enumerated() where t.count == 4 {
            let x = t[0].intValue, y = t[1].intValue, tw = t[2].intValue, th = t[3].intValue
            let src = CGRect(x: (i % cols) * tile, y: (i / cols) * tile, width: tw, height: th)
            guard let piece = atlas.cropping(to: src) else { continue }
            ctx.draw(piece, in: CGRect(x: x, y: h - y - th, width: tw, height: th))   // CG's origin is bottom-left
        }
        return ctx.makeImage().map { UIImage(cgImage: $0) }
    }

    /// Sets a published value only when it really changes. @Published tells SwiftUI on every set, even the
    /// same value, and every frame (5–8 a second) set online = true: each one redrew the remote and rebuilt
    /// the open … menu, which jumped back to the top while you scrolled it.
    func update<T: Equatable>(_ key: ReferenceWritableKeyPath<RemoteModel, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    func refreshState() async {
        guard let c = client else { return }
        lastState = Date()
        if let r = try? await c.call("state", timeout: 8) {
            apply(r.dict)
            update(\.online, true)
        }
    }

    private func apply(_ d: [String: Any]) {
        update(\.windows, (d["windows"] as? [[String: Any]] ?? []).compactMap(RWindow.init))
        update(\.monitors, (d["monitors"] as? [[String: Any]] ?? []).compactMap { m in
            guard let n = (m["n"] as? NSNumber)?.intValue, let r = Self.rect(m["rect"]) else { return nil }
            return RMonitor(id: n, rect: r)
        })
        let reqs = (d["requests"] as? [[String: Any]] ?? []).compactMap(RRequest.init)
        if reqs.map(\.id) != requests.map(\.id) {
            if reqs.count > requests.count { haptic(.warning) }
            requests = reqs
        }
        update(\.claudeLocked, d["claude_locked"] as? Bool ?? false)
        update(\.pcLocked, d["pc_locked"] as? Bool ?? false)
        update(\.unlockReady, d["unlock_ready"] as? Bool ?? false)
        update(\.frontAdmin, d["front_admin"] as? String ?? "")
        if Date().timeIntervalSince(darkSetAt) > 4 { update(\.screensDark, d["dark"] as? Bool ?? false) }
        update(\.claudeControl, d["claude_control"] as? Bool ?? false)
        update(\.hiddenCount, (d["hidden"] as? [Any])?.count ?? 0)
        if case .window(let h) = target, !windows.contains(where: { $0.id == h }) { target = .monitor(currentMonitor) }
    }

    // MARK: - input, in order (pointer moves and scrolls are merged so a slow link doesn't lag behind)

    private enum Action {
        case call(String, [String: Any])
        case move(CGPoint)
        case scroll(Int, Int)
    }

    private var queue: [Action] = []
    private var draining = false

    private func enqueue(_ a: Action) {
        lastInput = Date()
        switch (a, queue.last) {
        case (.move, .move?):
            queue[queue.count - 1] = a
        case (.scroll(let dy, let dx), .scroll(let y0, let x0)?):
            queue[queue.count - 1] = .scroll(dy + y0, dx + x0)
        default:
            queue.append(a)
        }
        guard !draining else { return }
        draining = true
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let a = queue.removeFirst()
            guard let c = client else { queue.removeAll(); break }
            do {
                switch a {
                case .call(let op, let args): _ = try await c.call(op, args, timeout: 10)
                case .move(let p): _ = try await c.call("move", ["x": Int(p.x), "y": Int(p.y)], timeout: 6)
                case .scroll(let dy, let dx): _ = try await c.call("scroll", ["dy": dy, "dx": dx], timeout: 6)
                }
                update(\.online, true)
            } catch {
                if case .call(let op, _) = a { show(Self.failText(op, error)) }
                if let e = error as? RemoteError, case .server(let s) = e, s.contains("isn't answering") { update(\.online, false) }
            }
        }
        draining = false
    }

    private static func failText(_ op: String, _ e: Error) -> String {
        let what = ["type": "Typing", "secret": "Typing", "click": "Click", "keys": "Keys", "focus": "Switching windows",
                    "clip.set": "Paste"][op] ?? "That"
        return "\(what) didn't reach the PC: \(e.localizedDescription)"
    }

    /// Moves the pointer (screen pixels), right away on the phone, queued to the PC.
    func moveCursor(to p: CGPoint) {
        let p = clampToDesktop(p)
        cursor.send(p)
        enqueue(.move(p))
    }

    func clampToDesktop(_ p: CGPoint) -> CGPoint {
        let all = monitors.map(\.rect).reduce(CGRect.null) { $0.union($1) }
        guard !all.isNull else { return p }
        // Clamp to the screen the point is on (or the nearest one), so the pointer never sits in a gap.
        let screen = monitors.first { $0.rect.contains(p) }?.rect
            ?? monitors.min { dist($0.rect, p) < dist($1.rect, p) }!.rect
        return CGPoint(x: min(max(p.x, screen.minX), screen.maxX - 1), y: min(max(p.y, screen.minY), screen.maxY - 1))
    }

    private func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return dx * dx + dy * dy
    }

    /// A click. at = nil clicks where the pointer is.
    func click(at p: CGPoint? = nil, button: String = "left", count: Int = 1) {
        var b = button
        if rightArmed { b = "right"; rightArmed = false }
        var args: [String: Any] = ["button": b, "count": count]
        if let p {
            let q = clampToDesktop(p)
            args["x"] = Int(q.x)
            args["y"] = Int(q.y)
            cursor.send(q)
        }
        if !held.isEmpty { args["mods"] = Array(held); held = [] }
        haptic(b == "right" ? .rigid : .light)
        enqueue(.call("click", args))
    }

    func press(_ down: Bool, at p: CGPoint? = nil) {
        var args: [String: Any] = ["button": "left", "down": down]
        if let p {
            let q = clampToDesktop(p)
            args["x"] = Int(q.x)
            args["y"] = Int(q.y)
            cursor.send(q)
        }
        if down { haptic(.medium) }
        enqueue(.call("button", args))
    }

    func scroll(dy: Int, dx: Int = 0) {
        guard dy != 0 || dx != 0 else { return }
        enqueue(.scroll(dy, dx))
    }

    func keys(_ combo: String, times: Int = 1) {
        var c = combo
        if !held.isEmpty {
            let order = ["ctrl", "alt", "shift", "win"].filter { held.contains($0) }
            c = (order + [combo]).joined(separator: "+")
            held = []
        }
        haptic(.light)
        enqueue(.call("keys", ["combo": c, "times": times]))
    }

    func toggleHeld(_ k: String) {
        if held.contains(k) { held.remove(k) } else { held.insert(k) }
        haptic(.light)
    }

    /// Types text on the PC. secret: the PC logs only its length and hides the window from Claude for a while.
    func type(_ text: String, enter: Bool, secret: Bool) {
        guard !text.isEmpty || enter else { return }
        var args: [String: Any] = ["text": text, "enter": enter]
        if let r = openRequest { args["req"] = r.id }
        haptic(.light)
        enqueue(.call(secret ? "secret" : "type", args))
        if !secret, testMode { testLog("remote typed=\(text)") }
    }

    /// One character from the live keyboard (sent as typed, no Enter).
    func liveKey(_ text: String) {
        if text == "\n" { enqueue(.call("keys", ["combo": "enter"])); return }
        enqueue(.call("type", ["text": text, "enter": false]))
    }

    /// Puts the pointer in the middle of what's on screen (a screen or a window) and brings it into view.
    func findPointer() {
        let r = lastFrame?.target ?? monitors.first { $0.id == currentMonitor }?.rect
        guard let r, r.width > 0 else { return }
        moveCursor(to: CGPoint(x: r.midX, y: r.midY))
        showPointer.send()
        haptic(.light)
    }

    /// Wallpaper Engine: a moving wallpaper makes every picture heavier, so it can be paused from here.
    func setWallpaper(paused: Bool) {
        wallpaperPaused = paused
        haptic(.light)
        enqueue(.call("wallpaper", ["action": paused ? "pause" : "play"]))
        show(paused ? "Wallpaper paused" : "Wallpaper playing")
    }

    private var darkSetAt = Date.distantPast

    /// Blacks out the PC's monitors (they also switch off after a minute with no input from here),
    /// so the room stays dark while the remote keeps working. A real mouse or key at the PC undoes it.
    func setDark(_ on: Bool) {
        screensDark = on
        darkSetAt = Date()
        haptic(.light)
        enqueue(.call("dark", ["on": on]))
        show(on ? "Screens dark at the PC" : "Screens back on")
    }

    // MARK: - PC sound

    /// Plays the PC's sound here: the PC captures what its speakers play and this phone asks for it
    /// about four times a second (about 16 KB a second of data). Off when you leave PC Remote.
    func setSound(_ on: Bool, quiet: Bool = false) {
        soundLoop?.cancel()
        soundLoop = nil
        soundOn = on
        if !quiet { haptic(.light) }
        guard on else {
            sound.stop()
            if let c = client { Task { _ = try? await c.call("audio", ["off": true], timeout: 5) } }
            if !quiet { show("PC sound off") }
            return
        }
        do {
            try sound.start()
        } catch {
            soundOn = false
            show("Couldn't play sound here: \(error.localizedDescription)")
            return
        }
        if !quiet { show("PC sound on") }
        soundLoop = Task { [weak self] in
            var pos = -1
            var fails = 0
            while !Task.isCancelled {
                guard let self, let c = self.client else { return }
                do {
                    let r = try await c.call("audio", ["since": pos], timeout: 6)
                    if let e = r.dict["error"] as? String, !e.isEmpty {
                        self.show("The PC couldn't capture its sound")
                        self.setSound(false, quiet: true)
                        return
                    }
                    pos = (r.dict["pos"] as? NSNumber)?.intValue ?? pos
                    self.sound.play(ulaw: r.blob)
                    fails = 0
                } catch {
                    fails += 1
                    if fails > 8 { self.show("PC sound stopped: the PC isn't answering"); self.setSound(false, quiet: true); return }
                }
                try? await Task.sleep(nanoseconds: 240_000_000)
            }
        }
    }

    // MARK: - screens and windows

    func switchScreen() {
        let ns = monitors.map(\.id).sorted()
        guard !ns.isEmpty else { return }
        switch target {
        case .window: target = .monitor(currentMonitor)
        case .monitor(let n):
            let i = ns.firstIndex(of: n) ?? 0
            target = .monitor(ns[(i + 1) % ns.count])
        }
        haptic(.light)
        refreshNow()
    }

    func show(monitor n: Int) {
        target = .monitor(n)
        refreshNow()
    }

    /// Brings a window to the front on the PC and shows only that window.
    func focus(_ w: RWindow, view: Bool = true) {
        haptic(.medium)
        Task {
            guard let c = client else { return }
            do {
                _ = try await c.call("focus", ["hwnd": w.id])
                if view { target = .window(w.id) }
                await refreshState()
                refreshNow()
            } catch {
                show(Self.failText("focus", error))
            }
        }
    }

    func windowAction(_ w: RWindow, _ action: String) {
        enqueue(.call("window", ["hwnd": w.id, "action": action]))
        Task { try? await Task.sleep(nanoseconds: 400_000_000); await refreshState(); refreshNow() }
    }

    func goTo(_ r: RRequest) {
        focusedRequest = r.id
        if let w = windows.first(where: { $0.id == r.hwnd }) {
            focus(w)
        } else if r.hwnd == 0 {
            target = .monitor(currentMonitor)
        }
    }

    func monitorOf(_ w: RWindow) -> Int {
        monitors.first { $0.rect.contains(CGPoint(x: w.rect.midX, y: w.rect.midY)) }?.id ?? 1
    }

    func refreshNow() {
        lastInput = Date()
        Task { await fetchFrame() }
    }

    // MARK: - lock screen

    /// Sends your Windows PIN or password (sealed like everything else) to the PC's unlock helper,
    /// which types it on the lock screen. Not kept anywhere on the phone.
    func unlockPC(_ pin: String) {
        guard !pin.isEmpty, !unlocking else { return }
        unlocking = true
        Task {
            defer { unlocking = false }
            guard let c = client else { return }
            // Face ID (or the phone's passcode) right before the PIN leaves the phone, every time.
            if !testMode {
                let ctx = LAContext()
                ctx.localizedFallbackTitle = "Use passcode"
                var err: NSError?
                if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
                    let ok = (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication,
                                                             localizedReason: "Unlock your PC")) ?? false
                    if !ok { show("Not unlocked: Face ID didn't confirm it"); return }
                }
            }
            do {
                let r = try await c.call("pc.unlock", ["pin": pin], timeout: 30)
                let result = r.dict["result"] as? String ?? ""
                switch result {
                case "unlocked":
                    haptic(.success)
                    pcLocked = false
                    bases = []
                    show("PC unlocked")
                case "not-locked":
                    show("The PC doesn't look locked, so nothing was typed")
                case "still-locked":
                    haptic(.error)
                    show("Still locked. Check the PIN and try again")
                case "too-many-tries":
                    haptic(.error)
                    show("Too many tries. Wait 15 minutes or unlock it at the PC")
                case "not-installed":
                    show("The unlock helper isn't installed on the PC")
                default:
                    haptic(.error)
                    show("Couldn't unlock it (\(result))")
                }
            } catch {
                haptic(.error)
                show("Couldn't reach the PC")
            }
            await refreshState()
        }
    }

    // MARK: - clipboard

    func copyFromPC() {
        Task {
            guard let c = client else { return }
            do {
                // The PC copies the selection first (Ctrl+C), so selecting text and tapping Copy is enough.
                let r = try await c.call("clip.get", ["copy": true])
                let fresh = r.dict["fresh"] as? Bool ?? true
                switch r.dict["kind"] as? String {
                case "text":
                    let t = r.dict["text"] as? String ?? ""
                    UIPasteboard.general.string = t
                    let n = t.count == 1 ? "1 character" : "\(t.count) characters"
                    show(fresh ? "Copied \(n) from the PC" : "Nothing selected, so I copied the PC's clipboard (\(n))")
                    testLog("remote clip=\(t)")
                case "files":
                    let list = (r.dict["files"] as? [[String: Any]] ?? []).compactMap(RFile.init)
                    files.show(list, from: "copied")
                    showFiles = true
                case "image":
                    if let img = UIImage(data: r.blob) {
                        UIPasteboard.general.image = img
                        show("Copied a picture from the PC")
                    }
                default:
                    show("The PC's clipboard is empty")
                }
                haptic(.success)
            } catch {
                show("Couldn't read the PC's clipboard: \(error.localizedDescription)")
            }
        }
    }

    /// Puts text on the PC's clipboard and pastes it where the cursor is (Ctrl+V).
    func pasteToPC(_ text: String, paste: Bool = true) {
        guard !text.isEmpty else { show("Your iPhone's clipboard has no text"); return }
        enqueue(.call("clip.set", ["text": text, "paste": paste]))
        show(paste ? "Pasted on the PC" : "On the PC's clipboard")
        haptic(.success)
    }

    // MARK: - requests from Claude

    func finish(_ r: RRequest, done: Bool, note: String = "", letClaudeSee: Bool = false) {
        Task {
            guard let c = client else { return }
            var args: [String: Any] = ["req": r.id, "outcome": done ? "done" : "cant", "note": note]
            if letClaudeSee { args["hide"] = false }
            do {
                _ = try await c.call("done", args)
                requests.removeAll { $0.id == r.id }
                if focusedRequest == r.id { focusedRequest = nil }
                show(done ? "Claude will pick it up from here" : "Told Claude you couldn't")
                haptic(.success)
            } catch {
                show("Couldn't tell Claude: \(error.localizedDescription)")
            }
        }
    }

    /// An admin window in front blocks clicks and keys, but switching windows still works: bring the
    /// next normal window (or the desktop) forward. The admin window stays open behind it.
    func awayFromAdmin() {
        Task {
            guard let c = client else { return }
            haptic(.light)
            do {
                let r = try await c.call("admin.away", timeout: 8)
                let app = r.dict["app"] as? String ?? ""
                show(r.dict["ok"] as? Bool == true ? "Switched to \(app.isEmpty ? "another window" : app)" : "Couldn't switch windows on the PC")
            } catch {
                show("Couldn't switch windows: \(error.localizedDescription)")
            }
            await refreshState()
        }
    }

    func setClaudeLocked(_ on: Bool) {
        Task {
            guard let c = client else { return }
            if let r = try? await c.call("lock", ["on": on]) {
                claudeLocked = r.dict["locked"] as? Bool ?? on
                show(on ? "Claude can't use the PC until you unlock it" : "Claude can use the PC again")
            }
        }
    }

    // MARK: - feedback

    func show(_ text: String) {
        toast = text
        let t = text
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if toast == t { toast = nil }
        }
    }

    func haptic(_ s: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: s).impactOccurred()
    }

    func haptic(_ n: UINotificationFeedbackGenerator.FeedbackType) {
        UINotificationFeedbackGenerator().notificationOccurred(n)
    }

    /// Simulator test only: a line in the mock PC's log.
    func testLog(_ line: String) {
        guard testMode, let c = client ?? pairing.flatMap({ try? RemoteClient($0) }) else { return }
        Task { _ = try? await c.call("testlog", ["line": line], timeout: 5) }
    }

    /// Simulator test: pair, look, type, copy, then report.
    func runSelfTest(link: String) async {
        guard let l = PairLink(link) else { return }
        var wrongPC = 0
        #if targetEnvironment(simulator)
        do { _ = try await RemoteClient.pair(PairLink(otherPC: l)) } catch RemoteError.wrongPC { wrongPC = 1 } catch {}
        #endif
        await pair(l)
        await connect()
        guard phase == .ready, let c = client else { testLog("remote test failed phase=\(phase)"); return }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        type("hello", enter: true, secret: false)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let f = lastFrame.map { "\(Int($0.image.size.width * $0.image.scale))x\(Int($0.image.size.height * $0.image.scale))" } ?? "none"
        var clip = "none"
        if let r = try? await c.call("clip.get"), let t = r.dict["text"] as? String { clip = t }
        testLog("remote ok paired=1 frame=\(f) clip=\(clip) windows=\(windows.count) screens=\(monitors.count)")
        // Changed parts: a few more pictures, which the mock PC sends as "same" and as two red tiles.
        for _ in 0 ..< 4 { await fetchFrame() }
        let px = lastFrame.map { "\(Int($0.image.size.width * $0.image.scale))x\(Int($0.image.size.height * $0.image.scale))" } ?? "none"
        testLog("remote2 diff full=\(diffStats.full) tiles=\(diffStats.tiles) same=\(diffStats.same) size=\(px)")
        // Files both ways.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-upload.txt")
        try? Data(repeating: 65, count: 400_000).write(to: tmp)
        await files.upload(tmp, name: "test-upload.txt")
        files.refresh()
        try? await Task.sleep(nanoseconds: 800_000_000)
        if let f = files.list.first { files.download(f) }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        files.share = nil
        // Sound: one poll, played through the engine.
        setSound(true, quiet: true)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        testLog("remote2 sound=\(soundOn ? "on" : "off")")
        setSound(false, quiet: true)
        showFiles = true
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        // Encryption: a wrong fingerprint was refused above; a changed reply is refused; a PC restart is picked up.
        var changed = 0, restart = 0, made = 0
        do { _ = try await c.call("test.corrupt") } catch RemoteError.badReply { changed = 1 } catch {}
        _ = try? await c.call("test.restart")
        if (try? await c.call("state")) != nil { restart = 1 }
        made = ((try? await c.call("test.sessions"))?.header["data"] as? NSNumber)?.intValue ?? 0
        testLog("remote2 crypto wrongpc=\(wrongPC) changed=\(changed) restart=\(restart) sessions=\(made)")
        try? await Task.sleep(nanoseconds: 500_000_000)
        testLog("remote2 done")
    }
}
