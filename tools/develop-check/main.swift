// Develop-screen path on the Mac: preview renders reuse the cached decode; shelf tiles from the photo.
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

let a = CommandLine.arguments   // metallib app-resources-dir dng out-dir
let device = MTLCreateSystemDefaultDevice()!
let library = try device.makeLibrary(URL: URL(fileURLWithPath: a[1]))
let resources = URL(fileURLWithPath: a[2])
FilmCatalogue.lutDirectory = resources.appending(path: "Stocks/LUTs")
let catalogue = try FilmCatalogue.load(from: resources.appending(path: "Stocks"))
let developer = try FilmDeveloper(device: device, library: library,
                                  spectralDirectory: { resources.appending(path: "Spectral/\($0.id)") })
let dng = URL(fileURLWithPath: a[3]), out = URL(fileURLWithPath: a[4])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func save(_ image: CGImage, _ name: String) {
    let d = CGImageDestinationCreateWithURL(out.appending(path: name) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, image, nil); CGImageDestinationFinalize(d)
}

let seed: UInt32 = 42
for (stockID, ev) in [("kodak_portra_400", 0.0), ("kodak_vision3_500t", 0.0), ("kodak_vision3_500t", -1.0), ("fujifilm_velvia_50", 0.0)] {
    let stock = catalogue.stock(stockID)!
    let start = Date()
    let p = try await developer.preview(rawAt: dng, stock: stock, settings: DevelopSettings(exposureEV: ev, grainSeed: seed))
    print(String(format: "preview %@ %+.1f EV: %d×%d %@ meter %+.2f  %.2fs", stockID, ev, p.image.width, p.image.height,
                 p.engine, p.meterEV, Date().timeIntervalSince(start)))
    save(p.image, "preview_\(stockID)_\(ev).jpg")
}
let tiles = try ShelfTileRenderer(device: device, library: library)
if let frame = try await developer.neutralPreviewFrame(exposureEV: 0) {
    let stocks = ["kodak_portra_400", "fujifilm_velvia_50", "ilford_hp5_plus", "lomography_lomochrome_turquoise"].compactMap(catalogue.stock)
    var images = TileImages()
    for _ in 0..<2 { images = await tiles.render(stocks, from: frame) }
    print("neutral frame \(frame.texture.width)×\(frame.texture.height); tiles \(images.images.count)")
    for (id, img) in images.images { save(img, "tile_\(id).jpg") }
}
await developer.releasePreview()
// The meter must not depend on the decode size: compare with the full-size develop.
let full = try await developer.develop(rawAt: dng, stock: catalogue.stock("kodak_portra_400")!)
print(String(format: "full develop %d×%d meter %+.2f", full.width, full.height, full.autoExposureEV))
