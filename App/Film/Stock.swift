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

    var lutInput: LUTInput { .displayP3 }
    var isApproximate: Bool { !flags.isEmpty }

    /// Viewfinder (33³, Display P3 in) and capture (49³, ACEScct in) LUTs in the bundle.
    var viewfinderLUTURL: URL? { FilmCatalogue.lutURL(id, "vf") }
    var captureLUTURL: URL? { FilmCatalogue.lutURL(id, "cap") }

    /// Name without the maker, for the roll strip: "Portra 400", "Velvia 50", "HP5 Plus".
    var shortName: String {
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

    /// Shelf section order.
    static let groups = ["Colour negative", "Slide", "Cinema", "Black & white", "Experimental"]

    static func load(from directory: URL? = Bundle.main.url(forResource: "Stocks", withExtension: nil)) throws -> FilmCatalogue {
        guard let directory else { throw CubeLUTError.missing("Stocks/catalogue.json") }
        return try JSONDecoder().decode(FilmCatalogue.self, from: Data(contentsOf: directory.appending(path: "catalogue.json")))
    }

    func stock(_ id: String) -> Stock? { stocks.first { $0.id == id } }

    /// Where the LUTs live; the Mac harness points this at the repo.
    nonisolated(unsafe) static var lutDirectory: URL? = Bundle.main.url(forResource: "Stocks", withExtension: nil)?
        .appending(path: "LUTs")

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

/// Settings saved beside each RAW so later renders know how it was shot.
struct Recipe: Codable, Sendable {
    var film: String
    var paper: String?
    var scanFilm: Bool = false
    var rawKind: String
    /// spektrafilm center-weighted auto-exposure before the film (else the camera's exposure).
    var autoExposure: Bool = true
    var capturedAt: Date
}
