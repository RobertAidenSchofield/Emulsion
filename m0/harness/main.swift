// Mac harness for FilmDeveloper: runs the app's capture render on DNGs.
// Build & run: m0/harness/run.sh
import Foundation
import Metal

let args = CommandLine.arguments
guard args.count >= 4 else {
    print("usage: develop <metallib> <stocks-dir> <out-dir> <dng>...")
    exit(2)
}
let library = URL(fileURLWithPath: args[1])
let stocksDir = URL(fileURLWithPath: args[2])
let outDir = URL(fileURLWithPath: args[3])
FilmCatalogue.lutDirectory = stocksDir.appending(path: "LUTs")
let catalogue = try FilmCatalogue.load(from: stocksDir)
let device = MTLCreateSystemDefaultDevice()!
let spectralDir = stocksDir.deletingLastPathComponent().appending(path: "Spectral")
let developer = try FilmDeveloper(device: device, library: try device.makeLibrary(URL: library),
                                  spectralDirectory: { spectralDir.appending(path: $0.id) })
// The default bag plus one slide and one B&W film from the wider shelf.
let stocks = (catalogue.defaultBag + ["fujifilm_velvia_50", "kodak_tmax_100"]).compactMap(catalogue.stock)

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
for dng in args.dropFirst(4).map(URL.init(fileURLWithPath:)) {
    for stock in stocks {
        let result = try await developer.develop(rawAt: dng, stock: stock)
        let out = outDir.appending(path: "\(dng.deletingPathExtension().lastPathComponent)__\(stock.id).jpg")
        try result.jpeg.write(to: out)
        print(String(format: "%@ %@ %d×%d %@ AE %+.2f EV %.2fs", dng.lastPathComponent, stock.id,
                     result.width, result.height, result.engine, result.autoExposureEV, result.seconds))
    }
}
