import CoreGraphics
import CoreImage
import FoundationModels
import ImageIO
import Vision

/// On-device Apple Intelligence for the film shelf: suggestions for a scene, search by mood,
/// frame and roll titles, and plain-words Lab explanations. Everything runs on the iPhone;
/// nothing leaves it. When Apple Intelligence is off or unsupported, callers hide these features.
enum FilmIntelligence {
    static var isAvailable: Bool { SystemLanguageModel.default.availability == .available }

    /// Why the features are hidden, for a footnote.
    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available: nil
        case .unavailable(.appleIntelligenceNotEnabled): "Turn on Apple Intelligence in Settings for film suggestions."
        case .unavailable(.modelNotReady): "Apple Intelligence is still downloading."
        case .unavailable: "Film suggestions need an iPhone with Apple Intelligence."
        }
    }

    /// Whether the on-device model can look at the picture itself (iOS 27); otherwise it reads
    /// Vision's scene labels.
    static var seesImages: Bool { SystemLanguageModel.default.capabilities.contains(.vision) }

    // MARK: Vision

    /// Vision's confident scene labels ("sky", "beach", "people"…), most confident first.
    static func sceneLabels(_ image: CGImage, limit: Int = 8) async -> [String] {
        guard let results = try? await ClassifyImageRequest().perform(on: image) else { return [] }
        return results.filter { $0.confidence > 0.25 }.sorted { $0.confidence > $1.confidence }
            .prefix(limit).map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
    }

    // MARK: Film suggestions

    struct Suggestion: Sendable, Identifiable, Hashable {
        let stockID: String
        let reason: String
        var id: String { stockID }
    }

    @Generable
    struct FilmPicks {
        @Guide(description: "The best films for this scene, best first", .count(3))
        var picks: [FilmPick]
    }

    @Generable
    struct FilmPick {
        @Guide(description: "A film id copied exactly from the list")
        var id: String
        @Guide(description: "Why it suits this scene, at most 12 words, no film name")
        var reason: String
    }

    /// Three films for what the camera (or the photo) shows.
    static func suggestFilms(for image: CGImage, orientation: CGImagePropertyOrientation = .up,
                             catalogue: FilmCatalogue) async throws -> [Suggestion] {
        let labels = await sceneLabels(image)
        let session = LanguageModelSession(instructions: """
            You are a film photographer choosing a film stock for a scene. Pick from the list only. \
            Weigh light (daylight, tungsten, night), subject (people, landscape, street) and mood. \
            W, C and G rate warmth, contrast and grain from 1 to 3.
            """)
        let picks = try await session.respond(generating: FilmPicks.self) {
            "Films:\n\(shelfListing(catalogue))"
            "Vision sees: \(labels.isEmpty ? "unknown" : labels.joined(separator: ", "))."
            if seesImages { Attachment(image, orientation: orientation).label("The scene") }
            "Choose three films for this scene."
        }.content.picks
        return unique(picks.compactMap { pick in
            resolve(pick.id, in: catalogue).map { Suggestion(stockID: $0.id, reason: tidy(pick.reason)) }
        })
    }

    // MARK: Search by mood

    @Generable
    struct MoodMatches {
        @Guide(description: "Film ids from the list that best fit the request, best first", .count(1...8))
        var ids: [String]
    }

    /// Films ranked for a description like "warm and nostalgic" or "moody night streets".
    static func search(_ query: String, catalogue: FilmCatalogue) async throws -> [String] {
        let session = LanguageModelSession(instructions: """
            You match a photographer's description of a look to film stocks. Pick from the list only. \
            W, C and G rate warmth, contrast and grain from 1 to 3.
            """)
        let ids = try await session.respond(generating: MoodMatches.self) {
            "Films:\n\(shelfListing(catalogue))"
            "The look they want: \(query)"
        }.content.ids
        var seen = Set<String>()
        return ids.compactMap { resolve($0, in: catalogue)?.id }.filter { seen.insert($0).inserted }
    }

    // MARK: Titles

    @Generable
    struct FrameTitle {
        @Guide(description: "A short evocative title for the photo, 2 to 5 words, no quotes or emoji")
        var title: String
    }

    /// "Golden hour, Saturday market".
    static func frameTitle(for image: CGImage, labels: [String], capturedAt: Date?) async throws -> String {
        let session = LanguageModelSession(instructions: "You title photographs for a contact sheet. Be specific and plain, never cheesy.")
        let when = capturedAt.map { $0.formatted(.dateTime.weekday(.wide).hour()) } ?? "unknown"
        let title = try await session.respond(generating: FrameTitle.self) {
            "Vision sees: \(labels.isEmpty ? "unknown" : labels.joined(separator: ", ")). Taken: \(when)."
            if seesImages { Attachment(image).label("The photo") }
            "Title this photo."
        }.content.title
        return tidy(title)
    }

    /// A roll's name from its frames' titles: "A weekend by the sea".
    static func rollTitle(frameTitles: [String], film: String) async throws -> String {
        let session = LanguageModelSession(instructions: "You name rolls of film from the photos on them. 2 to 6 words, plain, no quotes.")
        let title = try await session.respond(generating: FrameTitle.self) {
            "Film: \(film). Frames: \(frameTitles.joined(separator: "; "))."
            "Name this roll."
        }.content.title
        return tidy(title)
    }

    // MARK: The Lab, explained

    /// Two or three sentences on what the current print settings do to this photo.
    static func explainLab(stock: Stock, look: FilmLook, defaults: FilmLook, autoExposure: Bool,
                           exposureEV: Double, warmth: Double) async throws -> String {
        func change(_ name: String, _ v: Double, _ d: Double, _ unit: String) -> String? {
            abs(v - d) < 0.005 ? nil : String(format: "%@ %+.2f%@ (default %.2f)", name, v - d, unit, d)
        }
        let changes = [
            change("print exposure", look.printExposureEV, defaults.printExposureEV, " stops"),
            change("yellow filter", look.yellowCC, defaults.yellowCC, " CC"),
            change("magenta filter", look.magentaCC, defaults.magentaCC, " CC"),
            change("couplers", look.couplers, defaults.couplers, "×"),
            change("grain", look.grain, defaults.grain, "×"),
            change("halation", look.halation, defaults.halation, "×"),
            change("exposure", exposureEV, 0, " EV"),
            change("warmth", warmth * 100, 0, ""),
        ].compactMap { $0 }
        let session = LanguageModelSession(instructions: """
            You explain a colour darkroom to a photographer in plain words, 2 or 3 short sentences, \
            second person, no lists. Facts: more yellow filtration prints bluer, less prints yellower; \
            more magenta filtration prints greener, less prints more magenta. Print exposure darkens or \
            lightens the print. Couplers (DIR couplers) add colour separation and edge contrast between \
            layers. Halation is the red glow around highlights. Grain grows with faster films.
            """)
        return try await session.respond(to: """
            Film: \(stock.name) (\(stock.tagline ?? stock.subtitle)), \(stock.scanFilm ? "slide film, scanned" : "printed on \(FilmCatalogue.paperName(stock.paper))").
            Meter: \(autoExposure ? "Lab meter (re-meters to mid-grey)" : "the iPhone's exposure").
            Changes from this film's default: \(changes.isEmpty ? "none, it's the film's default look" : changes.joined(separator: ", ")).
            Explain what these settings do to the photo.
            """).content
    }

    // MARK: Helpers

    /// One line per film: "kodak_portra_400 | Portra 400 | Warm & natural | Soft skin… | W3 C1 G1".
    private static func shelfListing(_ catalogue: FilmCatalogue) -> String {
        catalogue.stocks.map { s in
            var line = "\(s.id) | \(s.shortName) | \(s.group) | \(s.tagline ?? s.subtitle)"
            if let sc = s.scales { line += " | W\(sc.warmth) C\(sc.contrast) G\(sc.grain)" }
            return line
        }.joined(separator: "\n")
    }

    /// The model sometimes returns a name instead of the id: match either.
    private static func resolve(_ answer: String, in catalogue: FilmCatalogue) -> Stock? {
        let a = answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = catalogue.stock(a) { return exact }
        let squash = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let key = squash(a)
        return catalogue.stocks.first { squash($0.id) == key || squash($0.name) == key || squash($0.shortName) == key }
    }

    private static func unique(_ s: [Suggestion]) -> [Suggestion] {
        var seen = Set<String>()
        return s.filter { seen.insert($0.stockID).inserted }
    }

    private static func tidy(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: " \n\"“”'.")).replacingOccurrences(of: "\n", with: " ")
    }
}

extension CameraFrameSnapshot {
    /// The frame as a CGImage (Display P3) and its upright orientation, for Vision and the model.
    func cgImage(context: CIContext = CIContext()) -> (CGImage, CGImagePropertyOrientation)? {
        guard let image = CIImage(mtlTexture: texture, options: [.colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!])?
            .oriented(.downMirrored),   // Metal textures are top-down; Core Image is bottom-up
              let cg = context.createCGImage(image, from: image.extent) else { return nil }
        let orientation: CGImagePropertyOrientation = switch ((quarterTurns % 4) + 4) % 4 {
        case 1: .right
        case 2: .down
        case 3: .left
        default: .up
        }
        return (cg, orientation)
    }
}
