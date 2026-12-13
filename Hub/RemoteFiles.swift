import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// PC Remote, part 6: files both ways, and the PC's sound.
// To the PC: photos or files go in 150 KB pieces (a sealed request is at most 256 KB) and land in
// Downloads\From iPhone. From there, one tap pastes the file into the window in front (a chat, an
// upload box), or shows it in File Explorer.
// From the PC: what's selected in File Explorer, or the newest files in Downloads or on the Desktop,
// in 1 MB pieces, then the share sheet (Save to Files, Save Image, AirDrop…).

struct RFile: Identifiable, Hashable {
    let id: String
    let name: String
    let size: Int64
    let date: Date?
    let folder: Bool

    init?(_ d: [String: Any]) {
        name = d["name"] as? String ?? ""
        folder = d["folder"] as? Bool ?? false
        id = d["id"] as? String ?? (folder ? "folder-\(name)" : "")
        guard !id.isEmpty, !name.isEmpty else { return nil }
        size = (d["size"] as? NSNumber)?.int64Value ?? 0
        date = (d["mtime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    var icon: String {
        if folder { return "folder.fill" }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "heic", "gif", "webp", "bmp": return "photo"
        case "mp4", "mov", "mkv", "avi", "webm": return "film"
        case "mp3", "wav", "m4a", "flac": return "waveform"
        case "pdf": return "doc.richtext"
        case "zip", "7z", "rar": return "doc.zipper"
        case "3mf", "stl", "step", "stp": return "cube"
        case "exe", "msi": return "app.badge"
        case "txt", "md", "log", "csv", "json": return "doc.text"
        default: return "doc"
        }
    }

    var detail: String {
        if folder { return "Folder: send the files inside it instead" }
        let s = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        guard let date else { return s }
        return s + " · " + date.formatted(.relative(presentation: .named))
    }
}

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor
final class RemoteFileStore: ObservableObject {
    enum Place: String, CaseIterable, Identifiable {
        case selected, downloads, desktop
        var id: String { rawValue }
        var title: String { ["selected": "Selected", "downloads": "Downloads", "desktop": "Desktop"][rawValue]! }
    }

    @Published var place: Place = .selected
    @Published var list: [RFile] = []
    @Published var loading = false
    @Published var note: String?
    @Published var sent: [RFile] = []
    @Published var busyName: String?
    @Published var progress: Double = 0
    @Published var share: SharedFile?

    unowned let model: RemoteModel
    private var job: Task<Void, Never>?
    /// The list was just handed over (Copy from PC): don't replace it when the sheet opens.
    var skipRefresh = false

    init(model: RemoteModel) {
        self.model = model
    }

    /// Files the PC already handed over (Copy from PC with files selected).
    func show(_ files: [RFile], from: String) {
        place = .selected
        list = files
        note = files.isEmpty ? "Nothing was selected." : nil
        skipRefresh = true
    }

    func refresh() {
        guard let c = model.client else { return }
        loading = true
        note = nil
        let p = place
        Task {
            defer { loading = false }
            do {
                let r = try await c.call("file.list", ["where": p.rawValue], timeout: 12)
                guard p == place else { return }
                list = (r.dict["files"] as? [[String: Any]] ?? []).compactMap(RFile.init)
                if list.isEmpty {
                    note = p == .selected
                        ? "Select files in File Explorer on the PC (it has to be the window in front), then tap Refresh."
                        : "No files there."
                }
            } catch {
                note = "Couldn't list the files: \(error.localizedDescription)"
            }
        }
    }

    // MARK: from the PC

    func download(_ f: RFile) {
        guard !f.folder, let c = model.client, busyName == nil else { return }
        busyName = f.name
        progress = 0
        job = Task {
            defer { busyName = nil }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FromPC", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(f.name)
            try? FileManager.default.removeItem(at: url)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            do {
                let h = try FileHandle(forWritingTo: url)
                defer { try? h.close() }
                var offset: Int64 = 0
                while !Task.isCancelled {
                    let r = try await c.call("file.get", ["id": f.id, "offset": offset], timeout: 30)
                    try h.write(contentsOf: r.blob)
                    offset += Int64(r.blob.count)
                    let size = (r.dict["size"] as? NSNumber)?.int64Value ?? max(offset, 1)
                    progress = size > 0 ? Double(offset) / Double(size) : 1
                    if r.dict["done"] as? Bool == true || r.blob.isEmpty { break }
                }
                guard !Task.isCancelled else { return }
                try? h.close()
                model.haptic(.success)
                model.testLog("remote2 download=ok \(offset)")
                share = SharedFile(url: url)
            } catch {
                model.show("Couldn't get \(f.name): \(error.localizedDescription)")
            }
        }
    }

    // MARK: to the PC

    func upload(_ url: URL, name: String, cleanup: Bool = false) async {
        guard let c = model.client else { return }
        busyName = name
        progress = 0
        defer {
            busyName = nil
            if cleanup { try? FileManager.default.removeItem(at: url) }
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let total = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            var offset: Int64 = 0
            var result: [String: Any] = [:]
            repeat {
                if Task.isCancelled { return }
                try h.seek(toOffset: UInt64(offset))
                let chunk = try h.read(upToCount: 150 * 1024) ?? Data()
                let r = try await c.call("file.put", ["id": id, "name": name, "offset": offset, "total": total,
                                                      "data": B64URL.encode(chunk)], timeout: 30)
                result = r.dict
                offset = (r.dict["got"] as? NSNumber)?.int64Value ?? (offset + Int64(chunk.count))
                progress = total > 0 ? Double(offset) / Double(total) : 1
                if chunk.isEmpty && offset < total { throw RemoteError.server("The file got shorter while sending.") }
            } while result["done"] as? Bool != true
            if let f = RFile(["id": result["id"] ?? "", "name": result["name"] ?? name, "size": NSNumber(value: total),
                              "mtime": NSNumber(value: Date().timeIntervalSince1970)]) {
                sent.insert(f, at: 0)
            }
            model.haptic(.success)
            model.show("\(name) is in Downloads › From iPhone")
            model.testLog("remote2 upload=ok \(total)")
        } catch {
            model.show("Couldn't send \(name): \(error.localizedDescription)")
        }
    }

    func uploadFiles(_ urls: [URL]) {
        job = Task {
            for u in urls { await upload(u, name: u.lastPathComponent) }
        }
    }

    func uploadPhotos(_ items: [PhotosPickerItem]) {
        job = Task {
            for (i, item) in items.enumerated() {
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyyMMdd_HHmmss"
                let stamp = fmt.string(from: Date())
                let base = "IMG_\(stamp)" + (items.count > 1 ? "_\(i + 1)" : "")
                if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                    await upload(movie.url, name: base + "." + movie.url.pathExtension.lowercased(), cleanup: true)
                    continue
                }
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    model.show("Couldn't read that photo")
                    continue
                }
                // Photos are usually HEIC, which Windows opens poorly: send a high-quality JPEG
                // (PNG and GIF stay as they are).
                let type = item.supportedContentTypes.first
                var out = data, ext = type?.preferredFilenameExtension ?? "jpg"
                if let t = type, t.conforms(to: .heic) || t.conforms(to: .heif) || t == .jpeg,
                   let img = UIImage(data: data), let jpg = img.jpegData(compressionQuality: 0.92) {
                    out = jpg
                    ext = "jpg"
                }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(base + "." + ext)
                do {
                    try out.write(to: url)
                    await upload(url, name: url.lastPathComponent, cleanup: true)
                } catch {
                    model.show("Couldn't read that photo")
                }
            }
        }
    }

    func cancel() {
        job?.cancel()
        busyName = nil
    }

    /// Puts a file that's on the PC on the PC's clipboard, and pastes it into the window in front.
    func pasteOnPC(_ f: RFile) {
        guard let c = model.client else { return }
        Task {
            do {
                _ = try await c.call("file.copy", ["id": f.id, "paste": true])
                model.haptic(.success)
                model.show("Pasted \(f.name) in the window in front")
            } catch {
                model.show("Couldn't paste it: \(error.localizedDescription)")
            }
        }
    }

    func copyOnPC(_ f: RFile) {
        guard let c = model.client else { return }
        Task {
            if (try? await c.call("file.copy", ["id": f.id])) != nil {
                model.show("\(f.name) is on the PC's clipboard")
            }
        }
    }

    func showOnPC(_ f: RFile) {
        guard let c = model.client else { return }
        Task {
            if (try? await c.call("file.show", ["id": f.id])) != nil {
                model.show("Opened File Explorer on the PC")
            }
        }
    }
}

/// A video from Photos, copied out of its temporary place.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { m in SentTransferredFile(m.url) } importing: { received in
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." +
                (received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension))
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedMovie(url: dst)
        }
    }
}

// MARK: - the Files sheet

struct RemoteFilesSheet: View {
    @ObservedObject var store: RemoteFileStore
    let done: () -> Void
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false

    var body: some View {
        NavigationStack {
            List {
                if let name = store.busyName {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView(value: store.progress).progressViewStyle(.circular)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).lineLimit(1)
                                Text("\(Int(store.progress * 100))%").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Cancel") { store.cancel() }.font(.subheadline)
                        }
                    }
                }
                Section {
                    HStack(spacing: 10) {
                        PhotosPicker(selection: $photos, maxSelectionCount: 10, matching: .any(of: [.images, .videos])) {
                            bigButton("photo.on.rectangle", "Photos")
                        }
                        Button { importing = true } label: { bigButton("folder", "Files") }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    ForEach(store.sent) { f in
                        row(f, action: { store.pasteOnPC(f) }, actionIcon: "doc.on.clipboard", actionLabel: "Paste in the window in front")
                            .contextMenu {
                                Button("Paste in the window in front", systemImage: "doc.on.clipboard") { store.pasteOnPC(f) }
                                Button("Copy on the PC", systemImage: "doc.on.doc") { store.copyOnPC(f) }
                                Button("Show in File Explorer", systemImage: "folder") { store.showOnPC(f) }
                            }
                    }
                } header: {
                    Text("Send to the PC")
                } footer: {
                    Text(store.sent.isEmpty ? "Lands in Downloads › From iPhone." : "Tap the clipboard to paste a file into the window in front, like a chat or an upload box.")
                }
                Section {
                    Picker("From", selection: $store.place) {
                        ForEach(RemoteFileStore.Place.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    if store.loading && store.list.isEmpty {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                    ForEach(store.list) { f in
                        row(f, action: { store.download(f) }, actionIcon: "arrow.down.circle", actionLabel: "Get it")
                            .disabled(f.folder)
                            .contextMenu {
                                if !f.folder {
                                    Button("Get it", systemImage: "arrow.down.circle") { store.download(f) }
                                    Button("Show in File Explorer", systemImage: "folder") { store.showOnPC(f) }
                                }
                            }
                    }
                    if let n = store.note {
                        Text(n).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text("Get from the PC")
                        Spacer()
                        Button { store.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                            .font(.footnote.weight(.semibold))
                            .textCase(nil)
                    }
                }
            }
            .navigationTitle("Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: done) } }
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                store.uploadPhotos(items)
                photos = []
            }
            .onChange(of: store.place) { _, _ in store.list = []; store.refresh() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
                if case .success(let urls) = r { store.uploadFiles(urls) }
            }
            .sheet(item: $store.share) { s in
                ShareSheet(items: [s.url]).ignoresSafeArea()
            }
            .task {
                if store.skipRefresh { store.skipRefresh = false } else { store.refresh() }
            }
        }
    }

    private func bigButton(_ icon: String, _ title: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 20, weight: .semibold))
            Text(title).font(.footnote.weight(.semibold))
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
    }

    private func row(_ f: RFile, action: @escaping () -> Void, actionIcon: String, actionLabel: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: f.icon).font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.name).lineLimit(1).truncationMode(.middle)
                Text(f.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            if !f.folder {
                Button(action: action) {
                    Image(systemName: actionIcon).font(.system(size: 20))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(actionLabel)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !f.folder { action() } }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - PC sound

/// Plays the PC's sound: 16 kHz mono mu-law from the PC, decoded here into a small queue.
final class RemotePCSound {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var queued = 0          // samples scheduled and not played yet
    private let lock = NSLock()
    private var running = false

    private static let table: [Float] = (0 ..< 256).map { i in
        let u = ~UInt8(i)
        let sign = u & 0x80, exp = Int((u >> 4) & 0x07), man = Int(u & 0x0F)
        var s = ((man << 3) + 0x84) << exp
        s -= 0x84
        return Float(sign != 0 ? -s : s) / 32768
    }

    func start() throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        player.stop()
        engine.stop()
        engine.detach(player)
        lock.lock(); queued = 0; lock.unlock()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func play(ulaw: Data) {
        guard running, !ulaw.isEmpty else { return }
        lock.lock()
        let behind = queued
        lock.unlock()
        // More than a second waiting (the phone fell behind): drop this piece so it stays close to live.
        if behind > 16000 { return }
        let n = ulaw.count
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        let out = buf.floatChannelData![0]
        let t = Self.table
        ulaw.withUnsafeBytes { raw in
            for i in 0 ..< n { out[i] = t[Int(raw[i])] }
        }
        lock.lock(); queued += n; lock.unlock()
        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queued = max(0, self.queued - n); self.lock.unlock()
        }
    }
}
