// Renders shelf tiles from a still image on the Mac, to check crop, rotation and colour.
import CoreGraphics
import Foundation
import ImageIO
import Metal
import MetalKit
import UniformTypeIdentifiers

let a = CommandLine.arguments  // metallib stocks-dir image out-dir
let device = MTLCreateSystemDefaultDevice()!
FilmCatalogue.lutDirectory = URL(fileURLWithPath: a[2]).appending(path: "LUTs")
let catalogue = try FilmCatalogue.load(from: URL(fileURLWithPath: a[2]))
let tiles = try ShelfTileRenderer(device: device, library: device.makeLibrary(URL: URL(fileURLWithPath: a[1])))
let texture = try MTKTextureLoader(device: device).newTexture(
    URL: URL(fileURLWithPath: a[3]), options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
let stocks = ["kodak_portra_400", "fujifilm_velvia_50", "ilford_hp5_plus"].compactMap(catalogue.stock)
for turns in [0, 1] {
    var images = TileImages()
    for _ in 0..<2 {   // LUTs load progressively; two passes load these three
        images = await tiles.render(stocks, from: CameraFrameSnapshot(texture: texture, backing: texture, quarterTurns: turns))
    }
    for (id, image) in images.images {
        let url = URL(fileURLWithPath: a[4]).appending(path: "\(id)_r\(turns).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
    print("quarterTurns \(turns): \(images.images.count) tiles")
}
