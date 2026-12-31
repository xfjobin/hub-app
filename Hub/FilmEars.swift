import AVFoundation
import WhisperKit

/// His words, written down on the phone by Whisper large-v3-turbo (his pick, Dec 31 2026) through WhisperKit.
/// The model is one download of about 630 MB from Hugging Face; after that nothing here uses the network.
///
/// He switches between French and English, so the sound is cut at the pauses and Whisper hears the language of each
/// piece by itself: with one language for the whole video, it translates the other one.
actor FilmEars {
    static let shared = FilmEars()
    static let rate = 16_000.0

    static var model: String {
        #if targetEnvironment(simulator)
        if let m = UserDefaults.standard.string(forKey: "filmModel") { return m }
        #endif
        return "openai_whisper-large-v3-v20240930_626MB"
    }

    private var pipe: WhisperKit?
    /// Words Whisper should expect. Tested Dec 31 2026: "breaker" in a French sentence came out "bréaquet" without them,
    /// and they added nothing to noise with nobody talking.
    private static let trade = "Breaker, panneau, 15 ampères, 20 ampères, 120 volts, marrette, conduit, loose, print, filament, buse."

    // MARK: the model

    private static let base: URL = {
        var u = URL.applicationSupportDirectory.appending(path: "whisper", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        return u
    }()

    private static var folder: URL { base.appending(path: "models/argmaxinc/whisperkit-coreml/\(model)", directoryHint: .isDirectory) }
    private static var downloaded: URL { base.appending(path: "\(model).downloaded") }

    var installed: Bool { FileManager.default.fileExists(atPath: Self.downloaded.path) }

    /// Loaded once on this version of iOS: the first load prepares the model for the phone's chip and takes a while.
    var warm: Bool { pipe != nil || UserDefaults.standard.string(forKey: "filmWarm") == Self.warmKey }
    private static var warmKey: String { model + ProcessInfo.processInfo.operatingSystemVersionString }

    func install(_ progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !installed else { return }
        let got = try await WhisperKit.download(variant: Self.model, downloadBase: Self.base) { progress($0.fractionCompleted) }
        guard got.standardizedFileURL.lastPathComponent == Self.model else { throw WhisperError.modelsUnavailable("unexpected model folder") }
        try Data().write(to: Self.downloaded)
    }

    func load() async throws {
        guard pipe == nil else { return }
        let first = !warm
        do {
            pipe = try await WhisperKit(WhisperKitConfig(modelFolder: Self.folder.path, tokenizerFolder: Self.base,
                                                         verbose: false, logLevel: .error, prewarm: first, load: true, download: false))
            UserDefaults.standard.set(Self.warmKey, forKey: "filmWarm")
        } catch {
            if first { try? FileManager.default.removeItem(at: Self.downloaded) }   // a broken download is fetched again
            throw error
        }
    }

    func rest() async {
        await pipe?.unloadModels()
        pipe = nil
    }

    // MARK: sound

    /// The video's sound as 16 kHz mono samples. No sound track: empty.
    static func sound(of video: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var all: [Float] = []
            while let buf = out.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(buf) else { continue }
                let bytes = CMBlockBufferGetDataLength(block)
                var part = [Float](repeating: 0, count: bytes / 4)
                part.withUnsafeMutableBytes { p in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: (bytes / 4) * 4, destination: p.baseAddress!)
                }
                all += part
            }
            if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
            return all
        }.value
    }

    private static let step = 480      // 30 ms

    private static func levels(_ s: [Float]) -> [Float] {
        stride(from: 0, to: max(0, s.count - step + 1), by: step).map { i in
            var e: Float = 0
            for k in i..<(i + step) { e += s[k] * s[k] }
            return (e / Float(step)).squareRoot()
        }
    }

    /// Louder than this is somebody talking (or a loud site: then the pieces are just longer).
    private static func threshold(_ lv: [Float]) -> Float {
        let sorted = lv.sorted()
        guard !sorted.isEmpty else { return 1 }
        let floor = sorted[sorted.count / 5], top = sorted[sorted.count * 95 / 100]
        return max(0.003, min(floor * 2.5, floor + (top - floor) * 0.3))
    }

    static func hasVoice(_ s: [Float]) -> Bool {
        let lv = levels(s)
        let t = threshold(lv)
        return lv.filter { $0 > t }.count >= 10      // 0.3 s in all; Whisper decides if it's really speech
    }

    /// Cut at pauses: pieces of 1.5 to 25 seconds, in samples.
    static func pieces(_ s: [Float]) -> [Range<Int>] {
        let lv = levels(s), t = threshold(lv)
        var runs: [Range<Int>] = []            // in 30 ms steps
        var start: Int?, quiet = 0
        for (i, v) in lv.enumerated() {
            if v > t { if start == nil { start = i }; quiet = 0 } else if let a = start {
                quiet += 1
                if quiet >= 15 { runs.append(a..<(i - quiet + 1)); start = nil; quiet = 0 }     // 0.45 s of quiet
            }
        }
        if let a = start { runs.append(a..<(lv.count - quiet)) }
        var out: [Range<Int>] = []
        for r in runs {
            if let last = out.last, r.lowerBound - last.upperBound < 50, last.count < 50 || r.count < 50, r.upperBound - last.lowerBound < 800 {
                out[out.count - 1] = last.lowerBound..<r.upperBound      // too short to hear a language: with its neighbour
            } else { out.append(r) }
        }
        var cut: [Range<Int>] = []
        for var r in out {
            while r.count > 833 {              // 25 s: cut at the quietest moment of the last 10
                let from = r.lowerBound + 500, to = r.lowerBound + 833
                let at = (from..<to).min { lv[$0] < lv[$1] } ?? to
                cut.append(r.lowerBound..<at)
                r = at..<r.upperBound
            }
            cut.append(r)
        }
        return cut.filter { $0.count >= 8 }.map { r in
            max(0, (r.lowerBound - 7) * step)..<min(s.count, (r.upperBound + 7) * step)
        }
    }

    // MARK: words

    func write(_ s: [Float], progress: @escaping @Sendable (Double) -> Void) async throws -> [FilmLine] {
        guard let pipe else { throw WhisperError.modelsUnavailable("not loaded") }
        var lines: [FilmLine] = []
        var language = "fr"
        let hint = pipe.tokenizer.map { t in t.encode(text: " " + Self.trade).filter { $0 < t.specialTokens.specialTokenBegin } }
        let all = Self.pieces(s)
        for (i, r) in all.enumerated() {
            let sound = Array(s[r])
            let t0 = Double(r.lowerBound) / Self.rate, long = Double(r.count) / Self.rate
            var said = try await hear(sound, hint, &language, pipe, t0, long)
            // The trade words can make Whisper stop early and lose what he said (Dec 31 2026: all of it, with a small
            // Whisper). Talking gives 10 letters a second or more, so when there's a lot less, listen again without them.
            if hint != nil, Double(Self.letters(said)) < long * 5 {
                let plain = try await hear(sound, nil, &language, pipe, t0, long)
                if Self.letters(plain) > Self.letters(said) { said = plain }
            }
            lines += said
            progress(Double(i + 1) / Double(all.count))
        }
        return lines
    }

    private static func letters(_ l: [FilmLine]) -> Int { l.reduce(0) { $0 + $1.text.count } }

    /// One piece of sound, as lines timed from the start of the video.
    private func hear(_ sound: [Float], _ hint: [Int]?, _ language: inout String, _ pipe: WhisperKit,
                      _ t0: Double, _ long: Double) async throws -> [FilmLine] {
        var found = try await pipe.transcribe(audioArray: sound, decodeOptions: Self.options(nil, hint))
        if let l = found.first?.language, l != "fr", l != "en" {      // he only speaks these two
            found = try await pipe.transcribe(audioArray: sound, decodeOptions: Self.options(language, hint))
        } else if let l = found.first?.language { language = l }
        var lines: [FilmLine] = []
        for seg in found.flatMap(\.segments) {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            FilmLog.add("heard\(hint == nil ? " plain" : "") \(found.first?.language ?? "?") \(String(format: "%.1f", t0 + Double(seg.start))) p=\(String(format: "%.2f", seg.avgLogprob)) quiet=\(String(format: "%.2f", seg.noSpeechProb)) \(text)")
            guard Self.real(text, seg) else { continue }
            let from = t0 + Double(seg.start)
            lines.append(FilmLine(t: from, end: max(from, min(t0 + Double(seg.end), t0 + long)), text: text, pic: nil))
        }
        return lines
    }

    private static func options(_ language: String?, _ hint: [Int]?) -> DecodingOptions {
        DecodingOptions(task: .transcribe, language: language, temperatureFallbackCount: 2, usePrefillPrompt: true,
                        detectLanguage: language == nil, skipSpecialTokens: true, promptTokens: hint)
    }

    /// Whisper makes up a few stock lines when it hears only noise: leave those out.
    private static func real(_ text: String, _ seg: TranscriptionSegment) -> Bool {
        guard text.contains(where: \.isLetter) || text.contains(where: \.isNumber) else { return false }
        if seg.avgLogprob < -1.2 || (seg.noSpeechProb > 0.7 && seg.avgLogprob < -0.7) || seg.compressionRatio > 2.8 { return false }
        if let f = text.first, let l = text.last, "*[(♪".contains(f), "*])♪".contains(l) { return false }      // "*thud*": a noise, not words
        let low = text.lowercased()
        return !["sous-titres", "sous-titrage", "amara.org", "radio-canada", "merci d'avoir regardé", "thanks for watching",
                 "thank you for watching", "subtitles by", "abonnez-vous"].contains { low.contains($0) }
    }
}
