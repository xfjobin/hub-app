@preconcurrency import AVFoundation
import Combine
import Network
import UIKit

// Film for Claude: Xavier films in the Hub while he talks, and Claude reads his words matched to sharp pictures.
// The video stays on this iPhone (and out of its iCloud backup). Only the words and the pictures go to his own Hub
// server, where the calendar connector's hub_video tool shows them to Claude.
//
//   FilmCamera.swift   the camera
//   FilmEars.swift     his words: Whisper, on the phone (WhisperKit)
//   FilmEyes.swift     which pictures go with them
//   FilmStore.swift    the videos on this phone, and the work after "stop"
//   FilmView.swift     the screens

struct FilmLine: Codable, Equatable {
    var t: Double
    var end: Double
    var text: String
    var pic: Int?
}

struct FilmPic: Codable, Equatable {
    var n: Int
    var t: Double
}

struct FilmClip: Codable, Identifiable, Equatable {
    enum Words: String, Codable { case pending, ready, none, failed }
    var id: String
    var filmed: Date
    var seconds: Double
    var words: Words = .pending
    var lines: [FilmLine] = []
    var pics: [FilmPic] = []
    var sent = false          // the Hub has this version of the pictures and words

    var finished: Bool { sent && words != .pending }
    var length: String { Self.clock(seconds) }

    static func clock(_ s: Double) -> String {
        let n = Int(max(0, s))
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n % 3600 / 60, n % 60) : String(format: "%d:%02d", n / 60, n % 60)
    }
}

/// French or English, like the rest of the Hub (the page tells the app its language: lang.set).
func filmText(_ en: String, _ fr: String) -> String {
    UserDefaults.standard.string(forKey: "hubLang") == "fr" ? fr : en
}

@MainActor
final class FilmRouter: ObservableObject {
    static let shared = FilmRouter()
    @Published var show = false
    func open() {
        guard RemoteRouter.shared.show else { show = true; return }
        RemoteRouter.shared.show = false          // one full screen at a time: PC Remote closes first
        Task { try? await Task.sleep(for: .milliseconds(700)); show = true }
    }
}

@MainActor
final class FilmStore: ObservableObject {
    enum Work: Equatable {
        case waiting
        case looking                 // choosing pictures
        case download(Double)        // Whisper, once
        case needsWifi               // no Wi-Fi for that download: he decides
        case setup                   // the iPhone prepares Whisper after the download (a minute, once)
        case writing(Double)         // his words
        case sending
        case failed(String)
    }

    static let shared = FilmStore()

    @Published private(set) var clips: [FilmClip] = []
    @Published private(set) var work: [String: Work] = [:]
    @Published var cellularOK = false

    private var running: Task<Void, Never>?
    private var queue: [String] = []
    private let network = NWPathMonitor()
    private var onWifi = true
    private var background: UIBackgroundTaskIdentifier = .invalid

    nonisolated static let root: URL = {
        var u = URL.applicationSupportDirectory.appending(path: "film", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true      // "the video stays on this iPhone" includes iCloud backups
        try? u.setResourceValues(v)
        return u
    }()

    private init() {
        clips = Self.load()
        Task { await rescue() }
        network.pathUpdateHandler = { path in
            let wifi = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in
                let store = FilmStore.shared
                let before = store.onWifi
                store.onWifi = wifi
                if wifi && !before { store.resume() }
            }
        }
        network.start(queue: DispatchQueue(label: "film-network"))
    }

    // MARK: files

    nonisolated static func folder(_ id: String) -> URL { root.appending(path: id, directoryHint: .isDirectory) }
    nonisolated static func video(_ id: String) -> URL { folder(id).appending(path: "video.mov") }
    nonisolated static func picture(_ id: String, _ n: Int) -> URL { folder(id).appending(path: String(format: "%02d.jpg", n)) }

    private static func load() -> [FilmClip] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let d = JSONDecoder()
        return names.compactMap { n in
            (try? Data(contentsOf: folder(n).appending(path: "clip.json"))).flatMap { try? d.decode(FilmClip.self, from: $0) }
        }
        .sorted { $0.filmed > $1.filmed }
    }

    /// The app was closed or crashed while filming: a readable video joins the list, an unreadable one goes.
    private func rescue() async {
        let known = Set(clips.map(\.id))
        for n in (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? [] where !known.contains(n) {
            let made = (try? FileManager.default.attributesOfItem(atPath: Self.video(n).path))?[.creationDate] as? Date
            if let made, Date().timeIntervalSince(made) < 30 { continue }      // being filmed right now
            if let made, let s = try? await AVURLAsset(url: Self.video(n)).load(.duration).seconds, s > 1 { await add(n, filmed: made) }
            else { try? FileManager.default.removeItem(at: Self.folder(n)) }
        }
    }

    private func save(_ clip: FilmClip) {
        if let i = clips.firstIndex(where: { $0.id == clip.id }) { clips[i] = clip } else { clips.insert(clip, at: 0) }
        if let data = try? JSONEncoder().encode(clip) {
            try? data.write(to: Self.folder(clip.id).appending(path: "clip.json"), options: .atomic)
        }
    }

    func clip(_ id: String) -> FilmClip? { clips.first { $0.id == id } }

    // MARK: in and out

    /// Where the camera writes the next video.
    static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
    }

    static func prepare(_ id: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        return video(id)
    }

    /// Stopped filming: the video is in place, the work starts.
    func add(_ id: String, filmed: Date) async {
        let seconds = (try? await AVURLAsset(url: Self.video(id)).load(.duration).seconds) ?? 0
        save(FilmClip(id: id, filmed: filmed, seconds: seconds.isFinite ? seconds : 0))
        enqueue(id)
    }

    /// A take he dropped before stopping: it never became a video of the list.
    func discard(_ id: String) {
        guard clip(id) == nil else { return }
        try? FileManager.default.removeItem(at: Self.folder(id))
    }

    /// His Delete: gone from the phone and from the Hub.
    func delete(_ id: String) {
        queue.removeAll { $0 == id }
        clips.removeAll { $0.id == id }
        work[id] = nil
        try? FileManager.default.removeItem(at: Self.folder(id))
        var gone = Self.unsentDeletes
        gone.append(id)
        Self.unsentDeletes = gone
        Task { await flushDeletes() }
    }

    private static var unsentDeletes: [String] {
        get { UserDefaults.standard.stringArray(forKey: "filmDeletes") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "filmDeletes") }
    }

    private func flushDeletes() async {
        for id in Self.unsentDeletes {
            guard let code = try? await FilmServer.delete(id), code == 200 || code == 404 else { continue }
            Self.unsentDeletes.removeAll { $0 == id }
        }
    }

    // MARK: the work after "stop"

    /// App opened, or Wi-Fi is back: finish what's left.
    func resume() {
        if !Self.unsentDeletes.isEmpty { Task { await flushDeletes() } }
        for c in clips where !c.finished { enqueue(c.id) }
    }

    func allowCellular() {
        cellularOK = true
        resume()
    }

    func retry(_ id: String) {
        guard var c = clip(id) else { return }
        if c.words == .failed { c.words = .pending; c.sent = false; save(c) }
        enqueue(id)
    }

    private func enqueue(_ id: String) {
        guard !queue.contains(id) else { return }
        queue.append(id)
        if work[id] == nil || work[id] == .needsWifi { work[id] = .waiting }
        guard running == nil else { return }
        running = Task {
            UIApplication.shared.isIdleTimerDisabled = true
            background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackground() }
            while let id = queue.first {
                await process(id)
                queue.removeAll { $0 == id }
            }
            await FilmEars.shared.rest()      // Whisper out of memory until the next video
            UIApplication.shared.isIdleTimerDisabled = false
            endBackground()
            running = nil
        }
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private func process(_ id: String) async {
        guard var c = clip(id), !c.finished else { return }
        let video = Self.video(id)
        do {
            if c.words == .pending {
                work[id] = .looking
                let sound = try await FilmEars.sound(of: video)
                let looks = try await FilmEyes.look(at: video)
                if !FilmEars.hasVoice(sound) {
                    try await choose(&c, looks: looks, lines: [], words: .none)
                } else {
                    if await !FilmEars.shared.installed {
                        // Whisper isn't here yet: Claude can already look at the pictures meanwhile.
                        try await choose(&c, looks: looks, lines: [], words: .pending)
                        try await send(&c)
                        guard onWifi || cellularOK else { work[id] = .needsWifi; return }
                        work[id] = .download(0)
                        try await FilmEars.shared.install { f in
                            Task { @MainActor in if case .download = FilmStore.shared.work[id] { FilmStore.shared.work[id] = .download(f) } }
                        }
                    }
                    if await !FilmEars.shared.warm { work[id] = .setup }
                    try await FilmEars.shared.load()
                    work[id] = .writing(0)
                    do {
                        let lines = try await FilmEars.shared.write(sound) { f in
                            Task { @MainActor in if case .writing = FilmStore.shared.work[id] { FilmStore.shared.work[id] = .writing(f) } }
                        }
                        work[id] = .looking
                        try await choose(&c, looks: looks, lines: lines, words: lines.isEmpty ? .none : .ready)
                    } catch {
                        FilmLog.add("words failed: \(error)")
                        try await choose(&c, looks: looks, lines: [], words: .failed)
                    }
                }
            }
            try await send(&c)
            work[id] = nil
        } catch {
            FilmLog.add("failed: \(error)")
            if clip(id) != nil { work[id] = .failed(error.localizedDescription) }
        }
    }

    private func choose(_ c: inout FilmClip, looks: [FilmLook], lines: [FilmLine], words: FilmClip.Words) async throws {
        let (times, matched) = FilmEyes.pick(looks, lines: lines, seconds: c.seconds)
        c.pics = try await FilmEyes.save(times, from: Self.video(c.id), to: { Self.picture(c.id, $0) })
        let there = Set(c.pics.map(\.n))
        c.lines = matched.map { l in var l = l; if let p = l.pic, !there.contains(p) { l.pic = nil }; return l }
        c.words = words
        c.sent = false
        if clip(c.id) != nil { save(c) }
    }

    private func send(_ c: inout FilmClip) async throws {
        guard clip(c.id) != nil else { return }      // deleted meanwhile
        work[c.id] = .sending
        for p in c.pics {
            try await FilmServer.put(c.id, picture: p.n, data: Data(contentsOf: Self.picture(c.id, p.n)))
        }
        try await FilmServer.put(c)
        guard clip(c.id) != nil else { return }
        c.sent = true
        save(c)
        FilmLog.add("sent words=\(c.words.rawValue) lines=\(c.lines.count) pics=\(c.pics.count)")
    }
}

/// The Hub server's side: calendar-mcp hub_film.py.
enum FilmServer {
    struct Refused: LocalizedError {
        let code: Int
        var errorDescription: String? {
            code == 0 ? filmText("The Hub isn't linked.", "Le Hub n'est pas relié.")
                : code == 507 ? filmText("The Hub server is full.", "Le serveur du Hub est plein.")
                : filmText("The Hub didn't take it (\(code)).", "Le Hub ne l'a pas pris (\(code)).")
        }
    }

    private static func request(_ path: String, _ method: String) async throws -> URLRequest {
        guard let link = await Refresher.link(), let url = URL(string: "\(link.base)/api/hub/film/\(path)") else { throw Refused(code: 0) }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        r.httpMethod = method
        r.setValue("Bearer \(link.token)", forHTTPHeaderField: "Authorization")
        return r
    }

    private static func run(_ r: URLRequest, _ body: Data?) async throws -> Int {
        let (_, answer) = body == nil ? try await URLSession.shared.data(for: r) : try await URLSession.shared.upload(for: r, from: body!)
        return (answer as? HTTPURLResponse)?.statusCode ?? 0
    }

    static func put(_ id: String, picture n: Int, data: Data) async throws {
        var r = try await request("\(id)/pic?n=\(n)", "POST")
        r.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        let code = try await run(r, data)
        guard code == 200 else { throw Refused(code: code) }
    }

    static func put(_ c: FilmClip) async throws {
        var r = try await request(c.id, "PUT")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "filmed": c.filmed.ISO8601Format(), "seconds": c.seconds, "words": c.words.rawValue,
            "lines": c.lines.map { ["t": $0.t, "end": $0.end, "text": $0.text, "pic": $0.pic ?? NSNull()] as [String: Any] },
            "pics": c.pics.map { ["n": $0.n, "t": $0.t] as [String: Any] },
        ]
        let code = try await run(r, JSONSerialization.data(withJSONObject: body))
        guard code == 200 else { throw Refused(code: code) }
    }

    static func delete(_ id: String) async throws -> Int { try await run(request(id, "DELETE"), nil) }
}

/// Notes for the simulator test (Tests/run_sim.sh, case film); nothing is kept on a real phone.
enum FilmLog {
    static func add(_ s: String) {
        #if targetEnvironment(simulator)
        print("[film] \(s)")
        guard let path = UserDefaults.standard.string(forKey: "filmLog") else { return }
        let line = Data("film \(s)\n".utf8)
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line); try? h.close() }
        else { try? line.write(to: URL(fileURLWithPath: path)) }
        #endif
    }
}
