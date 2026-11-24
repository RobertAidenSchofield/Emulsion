// Checks the Metal spectral stages against spektrafilm fixtures, stage by stage and end to end.
// Run: tools/spectral/check/run.sh
import Foundation
import Metal
import simd

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: spectral-check <metallib> <stock-dir>..."); exit(2) }
let device = MTLCreateSystemDefaultDevice()!
let pipeline = try SpectralPipeline(device: device, library: device.makeLibrary(URL: URL(fileURLWithPath: args[1])))

func readFixture(_ dir: URL, _ name: String) throws -> [SIMD4<Float>] {
    let data = try Data(contentsOf: dir.appending(path: "fixtures/\(name).f32"))
    let floats = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    return stride(from: 0, to: floats.count, by: 3).map { SIMD4(floats[$0], floats[$0 + 1], floats[$0 + 2], 1) }
}

func maxError(_ a: [SIMD4<Float>], _ b: [SIMD4<Float>]) -> (max: Float, mean: Float) {
    var worst: Float = 0, total: Float = 0
    for (x, y) in zip(a, b) {
        let d = simd_reduce_max(abs(SIMD3(x.x - y.x, x.y - y.y, x.z - y.z)))
        worst = max(worst, d.isNaN ? .infinity : d)
        total += d
    }
    return (worst, total / Float(a.count))
}

var failed = false
for path in args.dropFirst(2) {
    let dir = URL(fileURLWithPath: path)
    let stock = try SpectralStock(directory: dir, device: device)
    print(stock.manifest.film)
    for stage in SpectralStage.allCases {
        let out = try pipeline.run(stock, pixels: readFixture(dir, stage.inputTap), stages: stage...stage)
        let e = maxError(out, try readFixture(dir, stage.outputTap))
        print(String(format: "  %-14@ max %.2e  mean %.2e", "\(stage)", e.max, e.mean))
        if e.max > 1e-3 { failed = true }
    }
    let full = try pipeline.run(stock, pixels: readFixture(dir, "input"), stages: .filmExpose ... .scan)
    let e = maxError(full, try readFixture(dir, "rgb_uncompressed"))
    print(String(format: "  %-14@ max %.2e  mean %.2e  (= %.2f / %.3f in 8-bit levels)", "all stages",
                 e.max, e.mean, e.max * 255, e.mean * 255))
    if e.max * 255 > 1 { failed = true }
}
print(failed ? "FAIL" : "PASS")
exit(failed ? 1 : 0)
