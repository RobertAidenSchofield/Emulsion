// Checks for the Develop look controls and the on-device viewfinder LUT bake.
import CoreGraphics
import Foundation
import Metal
@main struct LookCheck {
    static func main() async throws {
        let a = CommandLine.arguments   // metallib app-resources spectral-data-dir dng out
        let device = MTLCreateSystemDefaultDevice()!
        let resources = URL(fileURLWithPath: a[2]), data = URL(fileURLWithPath: a[3]), out = URL(fileURLWithPath: a[5])
        FilmCatalogue.lutDirectory = resources.appending(path: "Stocks/LUTs")
        let catalogue = try FilmCatalogue.load(from: resources.appending(path: "Stocks"))
        let developer = try FilmDeveloper(device: device, library: try device.makeLibrary(URL: URL(fileURLWithPath: a[1])),
                                          spectralDirectory: { data.appending(path: $0.id) })
        let portra = catalogue.stock("kodak_portra_400")!

        // 1. Neutral rebuilds equal the exported tables.
        let full = try SpectralStockFull(directory: data.appending(path: portra.id), device: device)
        func floats(_ b: MTLBuffer) -> [Float] { Array(UnsafeBufferPointer(start: b.contents().bindMemory(to: Float.self, capacity: b.length / 4), count: b.length / 4)) }
        let ing = full.ingredients!
        func rel(_ x: [Float], _ y: [Float]) -> Float { zip(x, y).map { abs($0 - $1) }.max()! / y.map(abs).max()! }
        print(String(format: "print weights rebuilt vs exported: max rel %.2e", rel(ing.printWeights(yellowCC: 0, magentaCC: 0), floats(full.base.tables[5]))))
        print(String(format: "coupler curves rebuilt vs exported: max rel %.2e", rel(ing.curvesBeforeCouplers(amount: 1), floats(full.base.tables[2]))))

        // 2. On-device viewfinder bake, written for the Python comparison.
        let baked = try await developer.bakeViewfinderLUT(for: portra, look: .neutral)!.texture
        let n = baked.width
        var half = [Float16](repeating: 0, count: n * n * n * 4)
        baked.getBytes(&half, bytesPerRow: n * 8, bytesPerImage: n * n * 8, from: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0)
        var rgb = [Float](); for i in 0..<(n * n * n) { for c in 0..<3 { rgb.append(Float(half[i * 4 + c])) } }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try rgb.withUnsafeBytes { try Data($0).write(to: out.appending(path: "baked_portra400_vf.f32")) }
        print("baked viewfinder LUT \(n)³ written")

        // 3. Each control moves the picture the right way (2.5 MP preview, mean of display RGB).
        let dng = URL(fileURLWithPath: a[4])
        func mean(_ settings: DevelopSettings) async throws -> SIMD3<Double> {
            let p = try await developer.preview(rawAt: dng, stock: portra, settings: settings, maxPixels: 600_000)
            let ctx = CGContext(data: nil, width: p.image.width, height: p.image.height, bitsPerComponent: 8, bytesPerRow: p.image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(p.image, in: CGRect(x: 0, y: 0, width: p.image.width, height: p.image.height))
            let px = ctx.data!.bindMemory(to: UInt8.self, capacity: p.image.width * p.image.height * 4)
            var s = SIMD3<Double>.zero; let count = p.image.width * p.image.height
            for i in 0..<count { s += SIMD3(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2])) }
            return s / Double(count)
        }
        var base = DevelopSettings(grainSeed: 7)
        let m0 = try await mean(base)
        func report(_ name: String, _ change: (inout DevelopSettings) -> Void) async throws {
            var s = base; change(&s)
            let m = try await mean(s), d = m - m0
            print(String(format: "  %-24@ ΔR %+6.2f  ΔG %+6.2f  ΔB %+6.2f   (B−R %+6.2f)", name, d.x, d.y, d.z, d.z - d.x))
        }
        print(String(format: "neutral mean RGB %.1f %.1f %.1f", m0.x, m0.y, m0.z))
        try await report("print exposure +0.5 EV") { $0.look.printExposureEV = 0.5 }
        try await report("yellow filter +20 CC") { $0.look.yellowCC = 20 }
        try await report("magenta filter +20 CC") { $0.look.magentaCC = 20 }
        try await report("warmth +0.5") { $0.warmth = 0.5 }
        try await report("couplers 0×") { $0.look.couplers = 0 }
        try await report("halation 3×") { $0.look.halation = 3 }
        base.look.grain = 0; try await report("grain 0 vs 1 (mean)") { $0.look.grain = 1 }
    }
}
