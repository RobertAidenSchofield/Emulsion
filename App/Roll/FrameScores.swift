import CoreGraphics
import Foundation
import ImageIO
import Vision

/// "Best frames": what Vision sees in each developed frame, cached beside the roll
/// (Documents/Roll/scores.json):
/// - the aesthetics score (utility shots, like receipts and screenshots, never count),
/// - sharpness (variance of the Laplacian; blurry frames are left out),
/// - face capture quality (closed eyes, motion blur and turned-away faces score low),
/// - a feature print (near-duplicates count once, so a burst can't fill the stars),
/// - scene labels, and a short title from Apple Intelligence when it's on.
actor FrameScores {
    static let shared = FrameScores()
    /// Bump to re-analyse frames scored by an older version.
    static let version = 2

    struct Score: Codable, Sendable {
        let overall: Float
        let utility: Bool
        var version: Int? = nil
        var sharpness: Float? = nil
        /// The worst face's capture quality, 0…1; nil when there are no faces.
        var faceQuality: Float? = nil
        var faces: Int? = nil
        var print: FeaturePrintObservation? = nil
        var labels: [String]? = nil
        var title: String? = nil
    }

    /// Why frames were left out of Best frames.
    struct Best: Sendable {
        var ids: Set<String> = []
        var blurry = 0, eyes = 0, duplicates = 0

        var note: String? {
            let parts = [blurry > 0 ? "\(blurry) soft" : nil, eyes > 0 ? "\(eyes) with closed eyes or blurred faces" : nil,
                         duplicates > 0 ? "\(duplicates) near-duplicate\(duplicates == 1 ? "" : "s")" : nil].compactMap { $0 }
            return parts.isEmpty ? nil : "Passed over: " + parts.joined(separator: ", ")
        }
    }

    private var cache: [String: Score]
    private var rollTitles: [String: String]
    private var url: URL { RollStore.folder.appending(path: "scores.json") }
    private var titlesURL: URL { RollStore.folder.appending(path: "roll-titles.json") }

    init() {
        let folder = RollStore.folder
        cache = (try? Data(contentsOf: folder.appending(path: "scores.json")))
            .flatMap { try? JSONDecoder().decode([String: Score].self, from: $0) } ?? [:]
        rollTitles = (try? Data(contentsOf: folder.appending(path: "roll-titles.json")))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    func cached(_ ids: [String]) -> [String: Score] { cache.filter { ids.contains($0.key) } }

    /// Analyses developed frames that haven't been (or were by an older version).
    func score(_ shots: [Shot]) async -> [String: Score] {
        var changed = false
        for shot in shots where shot.isDeveloped && (cache[shot.id]?.version ?? 0) < Self.version {
            guard let score = await Self.analyse(shot.jpeg) else { continue }
            cache[shot.id] = score
            changed = true
        }
        if changed { persist() }
        return cache.filter { id, _ in shots.contains { $0.id == id } }
    }

    /// Titles for frames that have none (Apple Intelligence). Slower, so after the scores.
    func title(_ shots: [Shot]) async -> [String: Score] {
        guard FilmIntelligence.isAvailable else { return cache.filter { id, _ in shots.contains { $0.id == id } } }
        for shot in shots where shot.isDeveloped && cache[shot.id] != nil && cache[shot.id]?.title == nil {
            guard let image = Self.load(shot.jpeg, maxPixels: 768),
                  let title = try? await FilmIntelligence.frameTitle(for: image, labels: cache[shot.id]?.labels ?? [],
                                                                     capturedAt: shot.recipe()?.capturedAt) else { continue }
            cache[shot.id]?.title = title
            persist()
        }
        return cache.filter { id, _ in shots.contains { $0.id == id } }
    }

    /// The roll's name, from its frame titles; regenerated as the roll grows.
    func rollTitle(_ roll: FilmRoll, filmName: String) async -> String? {
        let titles = roll.frames.compactMap { cache[$0]?.title }
        guard titles.count >= 3 else { return nil }
        let key = "\(roll.id)|\(titles.count)"
        if let cached = rollTitles[key] { return cached }
        guard FilmIntelligence.isAvailable,
              let title = try? await FilmIntelligence.rollTitle(frameTitles: titles, film: filmName) else {
            return rollTitles.first { $0.key.hasPrefix(roll.id + "|") }?.value
        }
        rollTitles = rollTitles.filter { !$0.key.hasPrefix(roll.id + "|") }
        rollTitles[key] = title
        try? JSONEncoder().encode(rollTitles).write(to: titlesURL, options: .atomic)
        return title
    }

    private func persist() { try? JSONEncoder().encode(cache).write(to: url, options: .atomic) }

    // MARK: Analysis

    private static func analyse(_ jpeg: URL) async -> Score? {
        guard let aesthetics = try? await CalculateImageAestheticsScoresRequest().perform(on: jpeg) else { return nil }
        var score = Score(overall: aesthetics.overallScore, utility: aesthetics.isUtility, version: version)
        guard let image = load(jpeg, maxPixels: 1024) else { return score }
        score.sharpness = sharpness(image)
        if let faces = try? await DetectFaceCaptureQualityRequest().perform(on: image), !faces.isEmpty {
            score.faces = faces.count
            score.faceQuality = faces.compactMap { $0.captureQuality?.score }.min()
        }
        score.print = try? await GenerateImageFeaturePrintRequest().perform(on: image)
        score.labels = await FilmIntelligence.sceneLabels(image)
        return score
    }

    /// Variance of the Laplacian on luminance: high for crisp detail, low for blur.
    static func sharpness(_ image: CGImage) -> Float {
        let w = image.width, h = image.height
        guard w > 2, h > 2 else { return 0 }
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let context = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0, sumSq = 0.0
        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) {
                let i = row + x
                let l = Double(gray[i - 1]) + Double(gray[i + 1]) + Double(gray[i - w]) + Double(gray[i + w]) - 4 * Double(gray[i])
                sum += l
                sumSq += l * l
            }
        }
        let n = Double((w - 2) * (h - 2))
        return Float(sumSq / n - (sum / n) * (sum / n))
    }

    static func load(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: Choosing

    /// Best = the top third of the roll by aesthetics, leaving out utility shots, frames much
    /// softer than the roll's typical sharpness, frames whose faces scored poorly (closed eyes,
    /// blur), and near-duplicates of a frame already chosen.
    static func best(_ scores: [String: Score]) -> Best {
        var result = Best()
        let sharp = scores.values.compactMap(\.sharpness).sorted()
        let median = sharp.isEmpty ? nil : sharp[sharp.count / 2]
        let quota = max(1, scores.count / 3)
        var chosen: [Score] = []
        let ranked = scores.filter { !$0.value.utility && $0.value.overall > 0 }.sorted { $0.value.overall > $1.value.overall }
        for (id, s) in ranked {
            guard result.ids.count < quota else { break }
            if let median, let v = s.sharpness, sharp.count >= 3, v < median * 0.35 { result.blurry += 1; continue }
            if let q = s.faceQuality, q < 0.3 { result.eyes += 1; continue }
            if let p = s.print, chosen.contains(where: { c in c.print.flatMap { try? p.distance(to: $0) }.map { $0 < 0.35 } ?? false }) {
                result.duplicates += 1; continue
            }
            result.ids.insert(id)
            chosen.append(s)
        }
        return result
    }
}
