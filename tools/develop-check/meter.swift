import Foundation
import Metal
@main struct MeterCheck {
    static func main() async throws {
        let a = CommandLine.arguments
        let device = MTLCreateSystemDefaultDevice()!
        let resources = URL(fileURLWithPath: a[2])
        FilmCatalogue.lutDirectory = resources.appending(path: "Stocks/LUTs")
        let catalogue = try FilmCatalogue.load(from: resources.appending(path: "Stocks"))
        let developer = try FilmDeveloper(device: device, library: try device.makeLibrary(URL: URL(fileURLWithPath: a[1])),
                                          spectralDirectory: { _ in nil })
        for mp in [24_000_000, 12_000_000, 6_000_000, 4_000_000, 2_500_000, 1_000_000] {
            let p = try await developer.preview(rawAt: URL(fileURLWithPath: a[3]), stock: catalogue.stock("fujifilm_velvia_50")!,
                                                settings: DevelopSettings(), maxPixels: mp)
            print(String(format: "decode ≤ %4.1f MP → %d×%d  meter %+.2f", Double(mp) / 1e6, p.image.width, p.image.height, p.meterEV))
        }
    }
}
