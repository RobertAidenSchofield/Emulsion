import Foundation

/// The colour space a viewfinder LUT expects its input in. Every shelf LUT is baked with
/// Display P3 input (the camera's viewfinder frames); sRGB is kept for older .cube files.
enum LUTInput: Int32, Sendable {
    case displayP3 = 0
    case sRGB = 1
}

/// One film on the shelf (from Stocks/catalogue.json, baked by tools/catalogue/bake_catalogue.py).
struct Stock: Identifiable, Hashable, Sendable, Codable {
    let id: String          // Negs/spektrafilm profile slug, e.g. kodak_portra_400
    let name: String        // e.g. "Kodak Portra 400"
    let group: String       // shelf section: Colour negative, Slide, Cinema, Black & white, Experimental
    let type: String?       // negative / positive
    let use: String?        // still / cine
    let channel: String     // color / bw
    let paper: String?      // print profile; nil when the film is scanned directly (slides)
    let scanFilm: Bool
    let flags: [String]     // e.g. ["approximate"]: badge it, keep it out of the default bag
    let source: String      // profile credit
    /// Curation (tools/catalogue/curation.json): one sentence, W/C/G scales 1–3, chip name.
    let tagline: String?
    let scales: Scales?
    let chipName: String?

    struct Scales: Codable, Hashable, Sendable { let warmth: Int; let contrast: Int; let grain: Int }

    var lutInput: LUTInput { .displayP3 }
    var isApproximate: Bool { !flags.isEmpty }
    /// Runs the spectral engine (spektrafilm's tables are in the bundle): real grain, halation,
    /// couplers and the negative. Every other film runs the LUT engine, which approximates them.
    var isSpectral: Bool { FilmResources.spectralIDs.contains(id) }

    /// Viewfinder (33³, Display P3 in) and capture (49³, ACEScct in) LUTs in the bundle.
    var viewfinderLUTURL: URL? { FilmCatalogue.lutURL(id, "vf") }
    var captureLUTURL: URL? { FilmCatalogue.lutURL(id, "cap") }

    /// Name without the maker, for the roll strip: "Portra 400", "Velvia 50", "HP5 Plus".
    var shortName: String {
        if let chipName { return chipName }
        let makers = ["Kodak ", "Fujifilm ", "Ilford ", "Agfa ", "Lomography ", "Harman "]
        var short = name
        if let maker = makers.first(where: { short.hasPrefix($0) }) {
            short.removeFirst(maker.count)
        }
        return short.replacingOccurrences(of: " Professional", with: "")
    }

    /// One line under the name: what happens after the film is developed.
    var subtitle: String {
        let process = scanFilm ? "slide, scanned" : "printed on \(FilmCatalogue.paperName(paper))"
        return channel == "bw" ? "Black and white · \(process)" : process.prefix(1).uppercased() + process.dropFirst()
    }
}

struct FilmCatalogue: Sendable, Decodable {
    let version: Int
    let defaultBag: [String]
    let stocks: [Stock]
    /// Shelf sections, by feel (curation order).
    let groups: [String]

    static func load(from directory: URL? = FilmResources.url("Stocks")) throws -> FilmCatalogue {
        guard let directory else { throw CubeLUTError.missing("Stocks/catalogue.json") }
        return try JSONDecoder().decode(FilmCatalogue.self, from: Data(contentsOf: directory.appending(path: "catalogue.json")))
    }

    func stock(_ id: String) -> Stock? { stocks.first { $0.id == id } }

    /// Where the LUTs live; the Mac harness points this at the repo.
    nonisolated(unsafe) static var lutDirectory: URL? = FilmResources.url("Stocks")?.appending(path: "LUTs")

    static func lutURL(_ id: String, _ kind: String) -> URL? {
        lutDirectory?.appending(path: "\(id).\(kind).flut")
    }

    static func paperName(_ paper: String?) -> String {
        switch paper {
        case "kodak_portra_endura": "Portra Endura"
        case "fujifilm_crystal_archive_typeii": "Crystal Archive"
        case "kodak_2383": "Vision 2383"
        case "kodak_2302": "2302 print film"
        case "ilford_mgrc_deluxe_grade2": "Multigrade RC"
        case let other?: other.replacingOccurrences(of: "_", with: " ")
        case nil: "—"
        }
    }
}

/// Settings saved beside each RAW (`<shot>.json`) so it can be re-developed later.
struct Recipe: Codable, Sendable, Equatable {
    var film: String
    var paper: String?
    var scanFilm: Bool = false
    var rawKind: String
    /// spektrafilm center-weighted auto-exposure before the film (else the camera's exposure).
    var autoExposure: Bool = true
    /// Develop-screen exposure change, in stops.
    var exposureEV: Double = 0
    var capturedAt: Date
    var editedAt: Date?
    /// RAW white balance shift (Develop's Warmth), −1…1.
    var warmth: Double = 0
    /// Darkroom and emulsion settings (spectral films).
    var look = FilmLook.neutral
    /// "square" for shots framed in the iPhone Duo waist-level finder.
    var crop: String?
    /// The roll and frame number this shot was taken on.
    var roll: String?
    var frame: Int?
    /// Crop, light, colour and effects on top of the film (Develop's editor).
    var edit = PhotoEdit.neutral

    init(film: String, paper: String?, scanFilm: Bool = false, rawKind: String, autoExposure: Bool = true,
         exposureEV: Double = 0, capturedAt: Date, editedAt: Date? = nil) {
        self.film = film; self.paper = paper; self.scanFilm = scanFilm; self.rawKind = rawKind
        self.autoExposure = autoExposure; self.exposureEV = exposureEV
        self.capturedAt = capturedAt; self.editedAt = editedAt
    }

    /// Reads recipes from older builds too (fields added later default sensibly).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        film = try c.decode(String.self, forKey: .film)
        paper = try c.decodeIfPresent(String.self, forKey: .paper)
        scanFilm = try c.decodeIfPresent(Bool.self, forKey: .scanFilm) ?? false
        rawKind = try c.decodeIfPresent(String.self, forKey: .rawKind) ?? "RAW"
        autoExposure = try c.decodeIfPresent(Bool.self, forKey: .autoExposure) ?? true
        exposureEV = try c.decodeIfPresent(Double.self, forKey: .exposureEV) ?? 0
        capturedAt = try c.decodeIfPresent(Date.self, forKey: .capturedAt) ?? .now
        editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0
        look = try c.decodeIfPresent(FilmLook.self, forKey: .look) ?? .neutral
        crop = try c.decodeIfPresent(String.self, forKey: .crop)
        roll = try c.decodeIfPresent(String.self, forKey: .roll)
        frame = try c.decodeIfPresent(Int.self, forKey: .frame)
        edit = (try? c.decodeIfPresent(PhotoEdit.self, forKey: .edit)) ?? .neutral
    }

    func settings(grainSeed: UInt32) -> DevelopSettings {
        DevelopSettings(autoExposure: autoExposure, exposureEV: exposureEV, grainSeed: grainSeed, warmth: warmth, look: look,
                        squareCrop: crop == "square", edit: edit)
    }
}

/// Finds the film data (Stocks/, Spectral/): in this bundle, or, for the Photos extension, in
/// the containing app's bundle (…/Emulsion.app/PlugIns/X.appex → …/Emulsion.app), so the 48 MB of
/// film data ships once.
enum FilmResources {
    static func url(_ name: String) -> URL? {
        if let own = Bundle.main.url(forResource: name, withExtension: nil) { return own }
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let candidate = app.appending(path: name)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Films with exported spektrafilm tables (Spectral/<id>/manifest.json).
    static let spectralIDs: Set<String> = {
        guard let dir = url("Spectral"),
              let ids = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return Set(ids.filter { FileManager.default.fileExists(atPath: dir.appending(path: "\($0)/manifest.json").path) })
    }()
}
