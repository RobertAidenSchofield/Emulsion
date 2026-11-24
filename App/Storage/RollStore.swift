import Foundation

/// Saves shots to Documents/Roll, which the Files app shows under On My iPhone › Filmy.
enum RollStore {
    static var folder: URL {
        URL.documentsDirectory.appending(path: "Roll", directoryHint: .isDirectory)
    }

    /// Writes `FILMY_<timestamp>_<tag>.dng`; `tag` records the RAW pipeline (PRORAW / BAYER).
    static func saveDNG(_ data: Data, tag: String, date: Date = .now) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "FILMY_" + date.formatted(.iso8601
            .year().month().day().dateSeparator(.omitted)
            .time(includingFractionalSeconds: true).timeSeparator(.omitted)
            .dateTimeSeparator(.standard))
            .replacingOccurrences(of: ".", with: "_")
        let url = folder.appending(path: "\(name)_\(tag).dng")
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

    static func count() -> Int {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "dng" }.count) ?? 0
    }
}
