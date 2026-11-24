// Full-render check: the GPU spatial pipeline vs spektrafilm's full (non-LUT) render.
//   1. Deterministic parts (grain off): log E after halation/scatter, film density after
//      coupler diffusion, final display RGB, on a 1024 px photo at 6 µm pixels.
//   2. Grain, statistically: mean and RMS film density on flat grey patches.
// Run: tools/spectral/full-check/run.sh
import Foundation
import Metal
import simd

let args = CommandLine.arguments   // metallib stock-dir...
let device = MTLCreateSystemDefaultDevice()!
let renderer = try SpectralRenderer(device: device, library: device.makeLibrary(URL: URL(fileURLWithPath: args[1])))
let queue = device.makeCommandQueue()!

struct Fixture: Decodable { let file: String; let shape: [Int] }
struct Manifest: Decodable {
    struct Full: Decodable { let pixel_um: Double; let files: [String: Fixture] }
    struct Stats: Decodable { let mean: [[Double]]; let rms: [[Double]] }
    struct Grain: Decodable { let pixel_um: Double; let patch_px: Int; let scene_greys: [Double]; let grain: Stats; let clean: Stats }
    let film: String
    let full_fixture: Full?
    let grain_fixture: Grain
}

func readF32(_ url: URL) throws -> [Float] {
    try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

func makeTexture(_ rgb: [Float], _ w: Int, _ h: Int) -> MTLTexture {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
    d.usage = [.shaderRead]
    let t = device.makeTexture(descriptor: d)!
    var rgba = [Float](repeating: 1, count: w * h * 4)
    for i in 0..<(w * h) { for c in 0..<3 { rgba[i * 4 + c] = rgb[i * 3 + c] } }
    t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 16)
    return t
}

/// Copies a (private, float or half) texture back as RGB floats.
func readBack(_ t: MTLTexture) -> [Float] {
    let bpp = t.pixelFormat == .rgba32Float ? 16 : 8
    let buffer = device.makeBuffer(length: t.width * t.height * bpp, options: .storageModeShared)!
    let cb = queue.makeCommandBuffer()!, blit = cb.makeBlitCommandEncoder()!
    blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(), sourceSize: .init(width: t.width, height: t.height, depth: 1),
              to: buffer, destinationOffset: 0, destinationBytesPerRow: t.width * bpp, destinationBytesPerImage: t.width * t.height * bpp)
    blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    var out = [Float](repeating: 0, count: t.width * t.height * 3)
    for i in 0..<(t.width * t.height) {
        for c in 0..<3 {
            out[i * 3 + c] = bpp == 16
                ? buffer.contents().load(fromByteOffset: (i * 4 + c) * 4, as: Float.self)
                : Float(buffer.contents().load(fromByteOffset: (i * 4 + c) * 2, as: Float16.self))
        }
    }
    return out
}

func compare(_ name: String, _ a: [Float], _ b: [Float], levels: Bool = false) -> Float {
    let d = zip(a, b).map { abs($0 - $1) }.sorted()
    let mean = d.reduce(0, +) / Float(d.count), p99 = d[Int(Float(d.count) * 0.99)], mx = d.last!
    let scale: Float = levels ? 255 : 1
    print(String(format: "    %-26@ mean %.4f  p99 %.4f  max %.4f%@", name, mean * scale, p99 * scale, mx * scale, levels ? "  (8-bit levels)" : ""))
    return mean * scale
}

var failed = false
for path in args.dropFirst(2) {
    let dir = URL(fileURLWithPath: path)
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appending(path: "manifest.json")))
    let stock = try SpectralStockFull(directory: dir, device: device)
    print(manifest.film)

    if let full = manifest.full_fixture {
        let shape = full.files["full_input"]!.shape
        let (h, w) = (shape[0], shape[1])
        let scene = makeTexture(try readF32(dir.appending(path: "fixtures/full_input.f32")), w, h)
        let expected = { (k: String) in try readF32(dir.appending(path: "fixtures/\(k).f32")) }
        for format in [MTLPixelFormat.rgba32Float, .rgba16Float] {
            print("  grain off, \(format == .rgba32Float ? "float32" : "float16") intermediates, \(w)×\(h) at \(full.pixel_um) µm")
            let options = SpectralRenderOptions(pixelMicrons: Float(full.pixel_um), grain: false, format: format)
            let start = Date()
            let (out, taps) = try renderer.render(scene: scene, stock: stock, options: options, keepTaps: true)
            print(String(format: "    (%.2f s)", Date().timeIntervalSince(start)))
            _ = compare("log E film (halation)", readBack(taps.logExposure!), try expected("full_log_e_film"))
            _ = compare("film density (couplers)", readBack(taps.filmDensity!), try expected("full_cmy_film"))
            let levels = compare("output RGB", readBack(out), try expected("full_rgb_out"), levels: true)
            if levels > 1.0 { failed = true }
        }
    }

    // Grain statistics on flat patches.
    let g = manifest.grain_fixture
    let side = g.patch_px, w = side * g.scene_greys.count
    var rgb = [Float](repeating: 0, count: w * side * 3)
    for y in 0..<side { for x in 0..<w { for c in 0..<3 { rgb[(y * w + x) * 3 + c] = Float(g.scene_greys[x / side]) } } }
    let scene = makeTexture(rgb, w, side)
    var options = SpectralRenderOptions(pixelMicrons: Float(g.pixel_um), grain: true, format: .rgba32Float)
    options.halation = false
    options.couplerDiffusion = false
    let (_, taps) = try renderer.render(scene: scene, stock: stock, options: options, keepTaps: true)
    let d = readBack(taps.grainedDensity!)
    print("  grain RMS (film density) on flat patches, GPU vs spektrafilm:")
    for (i, grey) in g.scene_greys.enumerated() {
        var sum = SIMD3<Double>.zero, sq = SIMD3<Double>.zero, n = 0.0
        for y in 16..<(side - 16) { for x in (i * side + 16)..<((i + 1) * side - 16) {
            let v = SIMD3<Double>((0..<3).map { Double(d[(y * w + x) * 3 + $0]) })
            sum += v; sq += v * v; n += 1
        } }
        let mean = sum / n, rms = (sq / n - mean * mean).squareRoot()
        let ref = g.grain.rms[i], refMean = g.grain.mean[i]
        let ratio = (0..<3).map { rms[$0] / ref[$0] }
        print(String(format: "    scene %6.3f  RMS %.4f %.4f %.4f  ref %.4f %.4f %.4f  ratio %.2f %.2f %.2f  Δmean %+.3f",
                     grey, rms.x, rms.y, rms.z, ref[0], ref[1], ref[2], ratio[0], ratio[1], ratio[2],
                     (mean.x + mean.y + mean.z - refMean[0] - refMean[1] - refMean[2]) / 3))
        if ratio.contains(where: { abs($0 - 1) > 0.15 }) { failed = true }
    }
}
print(failed ? "FAIL" : "PASS")
exit(failed ? 1 : 0)
