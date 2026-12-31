import AVFoundation
import UIKit

/// One moment of the video, seen small: enough to tell a sharp, still picture from a blurry one, and one scene from another.
struct FilmLook {
    var t: Double
    var sharp: Float          // detail: high = in focus and still
    var motion: Float         // change since the look before, 0 to 255
    var small: [Float]        // 16 × 9 grey squares
}

/// Which pictures Claude gets: the sharpest one for each thing he says, one each time he holds still, and at least one
/// every few seconds, without sending the same view twice.
enum FilmEyes {
    static let gap = 0.2           // seconds between looks
    static let same: Float = 9     // two views closer than this are the same view

    static func look(at video: URL) async throws -> [FilmLook] {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            let reader = try AVAssetReader(asset: asset)
            let w = 256, h = 144
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            ])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var looks: [FilmLook] = [], before: [Float] = [], next = 0.0
            while let buf = out.copyNextSampleBuffer() {
                let t = CMSampleBufferGetPresentationTimeStamp(buf).seconds
                guard t >= next, let px = CMSampleBufferGetImageBuffer(buf) else { continue }
                next = t + gap
                autoreleasepool {
                    let grey = luma(px, w, h)
                    let motion = before.isEmpty ? 0 : zip(grey, before).reduce(Float(0)) { $0 + abs($1.0 - $1.1) } / Float(grey.count)
                    looks.append(FilmLook(t: t, sharp: detail(grey, w, h), motion: motion, small: squares(grey, w, h)))
                    before = grey
                }
            }
            if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
            return looks
        }.value
    }

    private static func luma(_ px: CVPixelBuffer, _ w: Int, _ h: Int) -> [Float] {
        CVPixelBufferLockBaseAddress(px, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(px, .readOnly) }
        var g = [Float](repeating: 0, count: w * h)
        guard let base = CVPixelBufferGetBaseAddressOfPlane(px, 0)?.assumingMemoryBound(to: UInt8.self) else { return g }
        let row = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
        let pw = min(w, CVPixelBufferGetWidthOfPlane(px, 0)), ph = min(h, CVPixelBufferGetHeightOfPlane(px, 0))
        for y in 0..<ph { for x in 0..<pw { g[y * w + x] = Float(base[y * row + x]) } }
        return g
    }

    private static func detail(_ g: [Float], _ w: Int, _ h: Int) -> Float {
        var s: Float = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let d = 4 * g[i] - g[i - 1] - g[i + 1] - g[i - w] - g[i + w]
                s += d * d
            }
        }
        return s / Float((w - 2) * (h - 2))
    }

    private static func squares(_ g: [Float], _ w: Int, _ h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: 144)
        for y in 0..<h { for x in 0..<w { out[(y * 9 / h) * 16 + x * 16 / w] += g[y * w + x] } }
        let n = Float(w * h) / 144
        return out.map { $0 / n }
    }

    static func distance(_ a: FilmLook, _ b: FilmLook) -> Float {
        zip(a.small, b.small).reduce(Float(0)) { $0 + abs($1.0 - $1.1) } / Float(max(1, a.small.count))
    }

    /// The times to keep, in order (picture 1 is the first), and the lines with the number of their picture.
    static func pick(_ looks: [FilmLook], lines: [FilmLine], seconds: Double) -> ([Double], [FilmLine]) {
        guard !looks.isEmpty else { return ([], lines) }
        let typical = max(1, looks.map(\.sharp).sorted()[looks.count / 2])
        func score(_ l: FilmLook) -> Float { min(4, l.sharp / typical) / (1 + l.motion / 6) }
        func best(_ a: Double, _ b: Double) -> Int? {
            looks.indices.filter { looks[$0].t >= a && looks[$0].t <= b }.max { score(looks[$0]) < score(looks[$1]) }
        }

        struct Want { var look: Int; var rank: Int; var line: Int? }
        var wants: [Want] = []
        for (i, l) in lines.enumerated() {                                  // what he talks about
            var a = l.t - 0.3, first = true
            let end = l.end + 0.5
            while a < end {
                let b = end - a > 9 ? a + 6 : end
                if let k = best(a, b) { wants.append(Want(look: k, rank: 2, line: first ? i : nil)) }
                first = false
                a = b + 0.01
            }
        }
        var i = 0
        while i < looks.count {                                             // where he holds still
            var j = i
            while j < looks.count, looks[j].motion < 4, looks[j].t - looks[i].t < 6 { j += 1 }
            if j > i, looks[j - 1].t - looks[i].t >= 0.8, let k = best(looks[i].t, looks[j - 1].t) {
                wants.append(Want(look: k, rank: 1, line: nil))
            }
            i = max(j, i + 1)
        }
        var a = 0.0
        while a < max(seconds, looks.last!.t) {                             // and nothing left out in between
            if let k = best(a, a + 3) { wants.append(Want(look: k, rank: 0, line: nil)) }
            a += 3
        }

        // One picture per view: what he talks about chooses first.
        struct Kept { var look: Int; var rank: Int }
        var kept: [Kept] = [], ofLine: [Int: Int] = [:]                     // line -> index in kept
        for w in wants.sorted(by: { ($0.rank, -$0.look) > ($1.rank, -$1.look) }) {
            if let k = kept.firstIndex(where: { distance(looks[$0.look], looks[w.look]) < same }) {
                if score(looks[w.look]) > score(looks[kept[k].look]) * 1.4 { kept[k].look = w.look }      // same view, much sharper
                if let l = w.line { ofLine[l] = k }
            } else {
                kept.append(Kept(look: w.look, rank: w.rank))
                if let l = w.line { ofLine[l] = kept.count - 1 }
            }
        }
        let most = min(40, max(10, Int((seconds / 3).rounded(.up))))
        var alive = Set(kept.indices)
        while alive.count > most {      // too many: drop the least useful, then the one most like another
            let drop = alive.min { x, y in
                func near(_ k: Int) -> Float { alive.filter { $0 != k }.map { distance(looks[kept[$0].look], looks[kept[k].look]) }.min() ?? 0 }
                return kept[x].rank != kept[y].rank ? kept[x].rank < kept[y].rank : near(x) < near(y)
            }!
            alive.remove(drop)
        }
        let order = alive.sorted { looks[kept[$0].look].t < looks[kept[$1].look].t }
        let number = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0 + 1) })
        let matched = lines.enumerated().map { n, l in
            var l = l
            l.pic = ofLine[n].flatMap { number[$0] }
            return l
        }
        return (order.map { looks[kept[$0].look].t }, matched)
    }

    /// Writes the pictures as JPEGs, upright, 1568 px on the long side (what Claude sees at full detail).
    static func save(_ times: [Double], from video: URL, to place: (Int) -> URL) async throws -> [FilmPic] {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 1568, height: 1568)
        g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
        g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)
        var out: [FilmPic] = []
        for (i, t) in times.enumerated() {
            guard let (cg, _) = try? await g.image(at: CMTime(seconds: t, preferredTimescale: 600)) else { continue }
            var data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.72)
            if let d = data, d.count > 900_000 { data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.45) }
            guard let data else { continue }
            try data.write(to: place(i + 1), options: .atomic)
            out.append(FilmPic(n: i + 1, t: t))
        }
        if out.isEmpty && !times.isEmpty { throw CocoaError(.fileReadCorruptFile) }
        return out
    }
}
