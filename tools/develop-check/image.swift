// Photos-extension path on the Mac: a finished JPEG through preview and full render.
import CoreGraphics
import Foundation
import ImageIO
import Metal
@main struct ImageCheck {
    static func main() async throws {
        let a = CommandLine.arguments   // metallib app-resources jpeg out
        let device = MTLCreateSystemDefaultDevice()!
        let resources = URL(fileURLWithPath: a[2])
        FilmCatalogue.lutDirectory = resources.appending(path: "Stocks/LUTs")
        let catalogue = try FilmCatalogue.load(from: resources.appending(path: "Stocks"))
        let developer = try FilmDeveloper(device: device, library: try device.makeLibrary(URL: URL(fileURLWithPath: a[1])),
                                          spectralDirectory: { resources.appending(path: "Spectral/\($0.id)") },
                                          spectralMaxPixels: 8_000_000)
        let url = URL(fileURLWithPath: a[3]), out = URL(fileURLWithPath: a[4])
        let source = FilmSource.image(url, orientation: 1)
        let input = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }!
        let size = CGSize(width: input[kCGImagePropertyPixelWidth] as! Int, height: input[kCGImagePropertyPixelHeight] as! Int)
        var edit = DevelopSettings(autoExposure: false, grainSeed: 9)
        for (id, warmth) in [("kodak_portra_400", 0.0), ("kodak_portra_400", 0.5), ("fujifilm_velvia_50", 0.0)] {
            edit.warmth = warmth
            let stock = catalogue.stock(id)!
            let p = try await developer.preview(source, stock: stock, settings: edit, maxPixels: 2_000_000)
            let start = Date()
            let r = try await developer.develop(source, stock: stock, settings: edit, quality: 0.95, outputSize: size)
            try r.jpeg.write(to: out.appending(path: "photos_\(id)_w\(warmth).jpg"))
            let written = CGImageSourceCreateWithData(r.jpeg as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }!
            print(String(format: "%@ warmth %+.1f: preview %d×%d %@; full render %d×%d (rendered %d×%d) in %.2fs",
                         id, warmth, p.image.width, p.image.height, p.engine,
                         written[kCGImagePropertyPixelWidth] as! Int, written[kCGImagePropertyPixelHeight] as! Int,
                         r.width, r.height, Date().timeIntervalSince(start)))
        }
        // Adjustment data round trip.
        struct Edit: Codable, Equatable { var film: String; var exposureEV: Double; var warmth: Double; var look: FilmLook; var grainSeed: UInt32 }
        var look = FilmLook(); look.yellowCC = 12; look.grain = 1.4
        let e = Edit(film: "kodak_vision3_500t", exposureEV: -0.3, warmth: 0.25, look: look, grainSeed: 42)
        let back = try JSONDecoder().decode(Edit.self, from: JSONEncoder().encode(e))
        print("adjustment data round trip:", back == e ? "identical" : "DIFFERENT")
        print("input \(Int(size.width))×\(Int(size.height))")
    }
}
