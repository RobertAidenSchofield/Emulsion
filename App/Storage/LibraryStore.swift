import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Imported photos (the Library tab), in Documents/Library: each original as it came (RAW, HEIC,
/// JPEG…), its developed print (`<name>.jpg`) and its recipe (`<name>.json`), like a shot.
/// An imported JPEG is stored as `.jpeg` so it never collides with its own print.
enum LibraryStore {
    static var folder: URL {
        URL.documentsDirectory.appending(path: "Library", directoryHint: .isDirectory)
    }

    /// Copies an imported file in under a new name and returns where it went.
    static func adopt(_ file: URL, suggestedName: String? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var ext = file.pathExtension.lowercased()
        if ext == "jpg" || ext.isEmpty { ext = "jpeg" }
        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.omitted)
            .time(includingFractionalSeconds: true).timeSeparator(.omitted).dateTimeSeparator(.standard))
            .replacingOccurrences(of: ".", with: "_")
        let target = folder.appending(path: "IMPORT_\(stamp)_\(UUID().uuidString.prefix(4)).\(ext)")
        try FileManager.default.copyItem(at: file, to: target)
        return target
    }

    /// Every imported photo, newest import first.
    static func shots() -> [Shot] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter(isOriginal).map(Shot.init(dng:)).sorted { $0.id > $1.id }
    }

    static func delete(_ shot: Shot) throws {
        for url in [shot.dng, shot.jpeg, shot.recipeURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// An original (not a print, recipe or anything else).
    private static func isOriginal(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ext != "jpg", let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .image)
    }

    /// EXIF orientation (1 = upright).
    static func orientation(of url: URL) -> Int32 {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let value = properties[kCGImagePropertyOrientation] as? NSNumber else { return 1 }
        return value.int32Value
    }

    /// When the photo was taken (EXIF), else when the file was made.
    static func captureDate(of url: URL) -> Date {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            if let date = formatter.date(from: text) { return date }
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.creationDate] as? Date ?? .now
    }
}
