import Foundation
import UniformTypeIdentifiers

/// Saves shots to Documents/Roll, which the Files app shows under On My iPhone › Emulsion.
enum RollStore {
    static var folder: URL {
        URL.documentsDirectory.appending(path: "Roll", directoryHint: .isDirectory)
    }

    /// Writes `EMULSION_<timestamp>_<tag>.dng`; `tag` records the RAW pipeline (PRORAW / BAYER).
    static func saveDNG(_ data: Data, tag: String, date: Date = .now, fileExtension: String = "dng") throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "EMULSION_" + date.formatted(.iso8601
            .year().month().day().dateSeparator(.omitted)
            .time(includingFractionalSeconds: true).timeSeparator(.omitted)
            .dateTimeSeparator(.standard))
            .replacingOccurrences(of: ".", with: "_")
        let url = folder.appending(path: "\(name)_\(tag).\(fileExtension)")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Writes the recipe as JSON next to its DNG (same name, .json).
    static func saveRecipe(_ recipe: Recipe, besideDNG dng: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(recipe).write(to: dng.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
    }

    /// Every shot in the roll, newest first.
    static func shots() -> [Shot] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { ["dng", "heic"].contains($0.pathExtension) }
            .map(Shot.init(dng:))
            .sorted { $0.id > $1.id }   // names start with the capture time
    }

    static func delete(_ shot: Shot) throws {
        for url in [shot.dng, shot.jpeg, shot.recipeURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        RollBook.remove(shot: shot.id)
    }

    static func count() -> Int {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { ["dng", "heic"].contains($0.pathExtension) }.count) ?? 0
    }
}

/// One shot: the RAW, its developed JPEG (once developed) and its recipe.
struct Shot: Identifiable, Hashable, Sendable {
    let dng: URL
    var id: String { dng.deletingPathExtension().lastPathComponent }
    var jpeg: URL { dng.deletingPathExtension().appendingPathExtension("jpg") }
    var recipeURL: URL { dng.deletingPathExtension().appendingPathExtension("json") }
    var isDeveloped: Bool { FileManager.default.fileExists(atPath: jpeg.path) }
    /// What gets developed: the RAW, or a finished image (front-camera shots and imported
    /// photos, both of which carry their EXIF orientation).
    var source: FilmSource {
        if dng.pathExtension.lowercased() == "dng" || UTType(filenameExtension: dng.pathExtension)?.conforms(to: .rawImage) == true {
            return .raw(dng)
        }
        return .image(dng, orientation: LibraryStore.orientation(of: dng))
    }

    /// Imported (Library tab) rather than shot with the camera.
    var isImported: Bool { dng.deletingLastPathComponent().standardizedFileURL == LibraryStore.folder.standardizedFileURL }

    func recipe() -> Recipe? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: recipeURL)).flatMap { try? decoder.decode(Recipe.self, from: $0) }
    }

    func save(_ recipe: Recipe) throws { try RollStore.saveRecipe(recipe, besideDNG: dng) }
}
