import Foundation
import Metal
import simd

// MARK: Manifest additions for the full render (tools/spectral/export_stock.py)

struct SpatialManifest: Decodable {
    struct Halation: Decodable {
        let active: Bool
        let scatter_amount: Double
        let scatter_core_um: [Double]
        let scatter_tail_um: [Double]
        let scatter_tail_weight: [Double]
        let strength: [Double]
        let first_sigma_um: [Double]
        let bounces: Int
        let bounce_decay: Double
        let renormalize: Bool
    }
    struct Couplers: Decodable { let size_um: Double; let tail_um: Double; let tail_weight: Double }
    struct Grain: Decodable {
        let active: Bool
        let particle_area_um2: Double
        let particle_scale: [Double]
        let particle_scale_layers: [Double]
        let density_min: [Double]
        let uniformity: [Double]
        let blur_px: Double
        let blur_dye_clouds: Double
        let density_max_layers: [[Double]]     // [layer][channel]
        let layer_table: SpectralManifest.Table
        let layer_table_density_max: [Double]
    }
    let film_format_mm: Double
    let halation: Halation
    let couplers_diffusion: Couplers
    let exp_gaussian_fit: [[Double]]           // [(amplitude, sigma / decay)]
    let grain: Grain
}

struct ScanLUTManifest: Decodable {
    let table: SpectralManifest.Table
    let size: Int
    let density_min: [Double]
    let density_max: [Double]
    let unsharp_sigma_px: Double
    let unsharp_amount: Double
}

struct FullManifest: Decodable {
    let spatial: SpatialManifest
    let scan_lut: ScanLUTManifest
}

// MARK: GPU blocks — must match SpectralStages.metal

struct GrainParamsGPU {
    var densityMaxLayer: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)
    var densityMinLayer: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)
    var particlesPerPixel: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)
    var uniformity: SIMD3<Float>
    var tableDensityMax: SIMD3<Float>
    var tableSize: UInt32
    var seed: UInt32
    var positive: UInt32
}

struct ScanTableParamsGPU {
    var densityMin: SIMD3<Float>
    var densityMax: SIMD3<Float>
    var size: UInt32
}

/// A stock ready for the full spectral render: per-pixel tables plus spatial data.
struct SpectralStockFull: @unchecked Sendable {
    var base: SpectralStock
    /// For rebuilding look-dependent tables (nil for exports without the enlarger section).
    let ingredients: LookIngredients?
    let spatial: SpatialManifest
    let scan: ScanLUTManifest
    let grainLayerTable: MTLBuffer
    let scanTable: MTLBuffer

    init(directory: URL, device: MTLDevice) throws {
        base = try SpectralStock(directory: directory, device: device)
        let full = try JSONDecoder().decode(FullManifest.self, from: Data(contentsOf: directory.appending(path: "manifest.json")))
        spatial = full.spatial
        scan = full.scan_lut
        func buffer(_ table: SpectralManifest.Table) throws -> MTLBuffer {
            let data = try Data(contentsOf: directory.appending(path: table.file))
            guard data.count == table.shape.reduce(1, *) * 4,
                  let b = data.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: data.count) })
            else { throw CubeLUTError.malformed(table.file) }
            return b
        }
        grainLayerTable = try buffer(spatial.grain.layer_table)
        scanTable = try buffer(scan.table)
        let manifest = base.manifest
        ingredients = try manifest.stages.enlarger.map {
            try LookIngredients(directory: directory, manifest: manifest, enlarger: $0)
        }
    }
}

struct SpectralRenderOptions {
    /// Film-plane size of one pixel; spektrafilm uses film_format_mm · 1000 / long side.
    var pixelMicrons: Float
    var exposureGain: Float = 1
    var grain = true
    var grainSeed: UInt32 = 0
    var halation = true
    var couplerDiffusion = true
    /// FilmLook multipliers: grain (0 = none; scales particle size so RMS scales about linearly)
    /// and halation strength.
    var grainAmount: Float = 1
    var halationAmount: Float = 1
    /// Scanner unsharp mask; off when baking LUTs (it mixes neighbouring grid entries).
    var unsharp = true
    /// Intermediate precision. Half floats halve memory; the checks also run with full floats.
    var format: MTLPixelFormat = .rgba16Float
}

/// Intermediate results, kept only when asked (fixture checks).
struct SpectralTaps {
    var logExposure: MTLTexture?   // after halation/scatter (spektrafilm LOG_E_FILM)
    var filmDensity: MTLTexture?   // after couplers, before grain (CMY_FILM with grain off)
    var grainedDensity: MTLTexture? // after grain (CMY_FILM)
}

/// spektrafilm's full render on the GPU: per-pixel spectral stages with the spatial effects
/// (scatter, halation, DIR coupler diffusion, grain, scanner unsharp mask) between them.
final class SpectralRenderer: @unchecked Sendable {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipelines: [String: MTLComputePipelineState] = [:]

    init(device: MTLDevice, library: MTLLibrary) throws {
        guard let queue = device.makeCommandQueue() else { throw DevelopError.gpu("no queue") }
        self.device = device
        self.queue = queue
        for name in ["sfFilmRaw", "sfMix", "sfLog", "sfSum3", "sfCouplerAmount", "sfDevelop", "sfGrainLayers",
                     "sfPrint", "sfScanTable", "sfUnsharpEncode", "sfBlurPass", "sfDownsample2", "sfUpsample", "sfNegative"] {
            guard let function = library.makeFunction(name: name) else { throw DevelopError.gpu("missing \(name)") }
            pipelines[name] = try device.makeComputePipelineState(function: function)
        }
    }

    /// Renders linear-AP1 `scene` to display-encoded Display P3.
    func render(scene: MTLTexture, stock: SpectralStockFull, options: SpectralRenderOptions,
                keepTaps: Bool = false) throws -> (output: MTLTexture, taps: SpectralTaps) {
        let w = scene.width, h = scene.height
        let pool = TexturePool(device: device, format: options.format)
        let gpu = try Encoder(queue: queue, pipelines: pipelines, pool: pool)
        let s = stock.spatial, px = options.pixelMicrons
        let stageParams = stock.base.params
        var taps = SpectralTaps()

        // 1. Film exposure (linear), then scatter + halation, then log.
        let raw = try pool.take(w, h)
        var filmExpose = stageParams.filmExpose
        var gain = options.exposureGain
        try gpu.dispatch("sfFilmRaw", w, h, textures: [scene, raw],
                         bytes: [bytes(&filmExpose), bytes(&gain)], buffers: [(stock.base.tables[0], 2)])
        let exposed = options.halation ? try halation(raw, s, px, options.halationAmount, gpu) : raw
        let logE = try pool.take(w, h)
        try gpu.dispatch("sfLog", w, h, textures: [exposed, logE])
        pool.give(exposed)
        if keepTaps { taps.logExposure = logE }

        // 2. Develop: coupler inhibition, blurred over 20 µm + a 200 µm tail, then the curves.
        var develop = stageParams.filmDevelop
        let inhibition = try pool.take(w, h)
        try gpu.dispatch("sfCouplerAmount", w, h, textures: [logE, inhibition],
                         bytes: [bytes(&develop)], buffers: [(stock.base.tables[1], 1)])
        let blurredInhibition = options.couplerDiffusion ? try couplerDiffusion(inhibition, s, px, gpu) : inhibition
        let density = try pool.take(w, h)
        try gpu.dispatch("sfDevelop", w, h, textures: [logE, blurredInhibition, density],
                         bytes: [bytes(&develop)], buffers: [(stock.base.tables[1], 1), (stock.base.tables[2], 2)])
        pool.give(blurredInhibition)
        if !keepTaps { pool.give(logE) }
        if keepTaps { taps.filmDensity = density }

        // 3. Grain.
        let grained = options.grain && s.grain.active && options.grainAmount > 0
            ? try grain(density, stock, px, options.grainSeed, options.grainAmount, gpu) : density
        if grained !== density && !keepTaps { pool.give(density) }
        if keepTaps { taps.grainedDensity = grained }

        // 4. Print.
        var printParams = stageParams.printExpose
        var printAxis = stageParams.printAxis
        let print = try pool.take(w, h)
        try gpu.dispatch("sfPrint", w, h, textures: [grained, print],
                         bytes: [bytes(&printParams), bytes(&printAxis)],
                         buffers: [(stock.base.tables[3], 2), (stock.base.tables[4], 3), (stock.base.tables[5], 4), (stock.base.tables[6], 5)])
        if !keepTaps { pool.give(grained) }

        // 5. Scan (table incl. gamut compression), unsharp mask, encode.
        var scanParams = ScanTableParamsGPU(densityMin: .init(stock.scan.density_min), densityMax: .init(stock.scan.density_max),
                                            size: UInt32(stock.scan.size))
        let linear = try pool.take(w, h)
        try gpu.dispatch("sfScanTable", w, h, textures: [print, linear], bytes: [bytes(&scanParams)],
                         buffers: [(stock.scanTable, 1)])
        pool.give(print)
        let sharpenSigma = Float(stock.scan.unsharp_sigma_px)
        var amount = Float(stock.scan.unsharp_amount)
        if !options.unsharp { amount = 0 }
        let blurred = sharpenSigma > 0 && amount > 0 ? try blur(linear, SIMD3(repeating: sharpenSigma), gpu) : linear
        let output = try pool.takeUnpooled(w, h)
        try gpu.dispatch("sfUnsharpEncode", w, h, textures: [linear, blurred, output],
                         bytes: [bytes(&amount)])

        try gpu.finish()
        return (output, taps)
    }

    /// The negative on a light box: film density (with grain) under the print's viewing light.
    func negative(density: MTLTexture, stock: SpectralStockFull) throws -> MTLTexture {
        let pool = TexturePool(device: device, format: density.pixelFormat)
        let gpu = try Encoder(queue: queue, pipelines: pipelines, pool: pool)
        let out = try pool.takeUnpooled(density.width, density.height)
        var params = stock.base.params.scan
        // Scan weights (viewing light × observer) with the film's unmeasured wavelengths removed.
        let weights = negativeWeights(stock)
        try gpu.dispatch("sfNegative", density.width, density.height, textures: [density, out], bytes: [bytes(&params)],
                         buffers: [(stock.base.tables[3], 1), (stock.base.tables[4], 2), (weights, 3)])
        try gpu.finish()
        return out
    }

    private func negativeWeights(_ stock: SpectralStockFull) -> MTLBuffer {
        let scan = stock.base.tables[9]
        guard let mask = stock.ingredients?.mask,
              let copy = device.makeBuffer(length: scan.length, options: .storageModeShared) else { return scan }
        let src = scan.contents().bindMemory(to: Float.self, capacity: scan.length / 4)
        let dst = copy.contents().bindMemory(to: Float.self, capacity: scan.length / 4)
        for i in 0..<(scan.length / 4) { dst[i] = src[i] * Float(mask[min(i / 3, mask.count - 1)]) }
        return copy
    }

    // MARK: Effects

    /// spektrafilm apply_halation_um: energy-preserving scatter (Gaussian core + exponential
    /// tail), then additive multi-bounce halation, optionally renormalised.
    private func halation(_ raw: MTLTexture, _ s: SpatialManifest, _ px: Float, _ halationAmount: Float, _ gpu: Encoder) throws -> MTLTexture {
        let h = s.halation
        guard h.active else { return raw }
        var current = raw
        let amount = Float(h.scatter_amount)
        let tailWeight = SIMD3<Float>(h.scatter_tail_weight)
        if amount > 0 {
            let core = try blur(raw, SIMD3<Float>(h.scatter_core_um) / px, gpu)
            var mixed = try mix(raw, SIMD3(repeating: 1 - amount), core, amount * (1 - tailWeight), gpu)
            gpu.pool.give(core)
            let decay = SIMD3<Float>(h.scatter_tail_um) / px
            for fit in s.exp_gaussian_fit {
                let component = try blur(raw, Float(fit[1]) * decay, gpu)
                let next = try mix(mixed, SIMD3(repeating: 1), component, amount * tailWeight * Float(fit[0]), gpu)
                gpu.pool.give(component); gpu.pool.give(mixed)
                mixed = next
            }
            current = mixed
        }
        let strength = SIMD3<Float>(h.strength) * halationAmount
        if h.bounces >= 1, any(strength .> 0) {
            let decays = (1...h.bounces).map { pow(Float(h.bounce_decay), Float($0 - 1)) }
            let total = decays.reduce(0, +)
            let norm: SIMD3<Float> = h.renormalize ? 1 / (1 + strength) : SIMD3(repeating: 1)
            let source = current
            var acc = try mix(source, norm, source, SIMD3(repeating: 0), gpu)
            for (k, d) in decays.enumerated() {
                let sigma = SIMD3<Float>(h.first_sigma_um) * sqrt(Float(k + 1)) / px
                let bounce = try blur(source, sigma, gpu)
                let next = try mix(acc, SIMD3(repeating: 1), bounce, strength * (d / total) * norm, gpu)
                gpu.pool.give(bounce); gpu.pool.give(acc)
                acc = next
            }
            if source !== raw { gpu.pool.give(source) }
            current = acc
        }
        if current !== raw { gpu.pool.give(raw) }
        return current
    }

    /// (1 − w)·Gauss(σ) + w·Exp(λ) of the coupler inhibitor amount (compute_exposure_correction_dir_couplers).
    private func couplerDiffusion(_ amount: MTLTexture, _ s: SpatialManifest, _ px: Float, _ gpu: Encoder) throws -> MTLTexture {
        let c = s.couplers_diffusion
        guard c.size_um > 0 else { return amount }
        let weight = Float(c.tail_weight)
        let core = try blur(amount, SIMD3(repeating: Float(c.size_um) / px), gpu)
        var acc = try mix(core, SIMD3(repeating: 1 - weight), core, SIMD3(repeating: 0), gpu)
        gpu.pool.give(core)
        let decay = Float(c.tail_um) / px
        for fit in s.exp_gaussian_fit {
            let component = try blur(amount, SIMD3(repeating: Float(fit[1]) * decay), gpu)
            let next = try mix(acc, SIMD3(repeating: 1), component, SIMD3(repeating: weight * Float(fit[0])), gpu)
            gpu.pool.give(component); gpu.pool.give(acc)
            acc = next
        }
        gpu.pool.give(amount)
        return acc
    }

    /// spektrafilm apply_grain_to_density_layers (micro-structure is inactive above ~0.6 µm pixels).
    private func grain(_ density: MTLTexture, _ stock: SpectralStockFull, _ px: Float, _ seed: UInt32,
                       _ amount: Float, _ gpu: Encoder) throws -> MTLTexture {
        let g = stock.spatial.grain
        let w = density.width, h = density.height
        let dml = g.density_max_layers.map { SIMD3<Float>($0) }            // [layer] per channel
        let total = dml[0] + dml[1] + dml[2]
        let fractions = dml.map { $0 / total }
        let dmin = SIMD3<Float>(g.density_min)
        let minLayers = fractions.map { $0 * dmin }
        let maxLayers = zip(dml, minLayers).map { $0 + $1 }
        // Grain RMS ∝ √(particle area), so area × amount² scales the grain about linearly.
        let particleArea = Float(g.particle_area_um2) * amount * amount * SIMD3<Float>(g.particle_scale)
        let particles = (0..<3).map { l in px * px * fractions[l] / (particleArea * Float(g.particle_scale_layers[l])) }
        var params = GrainParamsGPU(
            densityMaxLayer: (maxLayers[0], maxLayers[1], maxLayers[2]),
            densityMinLayer: (minLayers[0], minLayers[1], minLayers[2]),
            particlesPerPixel: (particles[0], particles[1], particles[2]),
            uniformity: SIMD3(g.uniformity), tableDensityMax: SIMD3(g.layer_table_density_max),
            tableSize: UInt32(g.layer_table.shape[0]), seed: seed,
            positive: stock.base.params.filmDevelop.positive)
        let layers = try (0..<3).map { _ in try gpu.pool.take(w, h) }
        try gpu.dispatch("sfGrainLayers", w, h, textures: [density] + layers,
                         bytes: [bytes(&params)], buffers: [(stock.grainLayerTable, 1)])
        // Dye clouds: each layer blurred by blur_dye_clouds·√(optical density of one grain), in pixels.
        var blurred: [MTLTexture] = []
        for l in 0..<3 {
            let odParticle = maxLayers[l] / particles[l]
            let sigma = Float(g.blur_dye_clouds) * odParticle.squareRoot()
            blurred.append(g.blur_dye_clouds > 0 ? try blur(layers[l], sigma, gpu) : layers[l])
            if blurred[l] !== layers[l] { gpu.pool.give(layers[l]) }
        }
        var offset = dmin
        let summed = try gpu.pool.take(w, h)
        try gpu.dispatch("sfSum3", w, h, textures: blurred + [summed], bytes: [bytes(&offset)])
        blurred.forEach { gpu.pool.give($0) }
        guard g.blur_px > 0 else { return summed }
        let out = try blur(summed, SIMD3(repeating: Float(g.blur_px)), gpu)
        gpu.pool.give(summed)
        return out
    }

    // MARK: Primitives

    private func mix(_ x: MTLTexture, _ a: SIMD3<Float>, _ y: MTLTexture, _ b: SIMD3<Float>, _ gpu: Encoder) throws -> MTLTexture {
        let out = try gpu.pool.take(x.width, x.height)
        var a = a, b = b
        try gpu.dispatch("sfMix", x.width, x.height, textures: [x, y, out], bytes: [bytes(&a), bytes(&b)])
        return out
    }

    /// Per-channel Gaussian (truncate 3σ, reflect edges). Small σ: direct separable passes.
    /// Large σ: box-downsample until σ is ~3 px, blur there, upsample; the downsample and the
    /// bilinear upsample add a little blur of their own, which is subtracted from σ².
    func blur(_ src: MTLTexture, _ sigma: SIMD3<Float>, _ gpu: Encoder) throws -> MTLTexture {
        let positive = [sigma.x, sigma.y, sigma.z].filter { $0 > 0 }
        guard let smallest = positive.min() else { return try mix(src, .one, src, .zero, gpu) }
        let levels = smallest > 6 ? Int(floor(log2(smallest / 3))) : 0
        var level = src
        var chain: [MTLTexture] = []
        for _ in 0..<levels {
            let next = try gpu.pool.take((level.width + 1) / 2, (level.height + 1) / 2)
            try gpu.dispatch("sfDownsample2", next.width, next.height, textures: [level, next])
            chain.append(next)
            level = next
        }
        let scale = Float(1 << levels)
        let extra = levels == 0 ? 0 : (scale * scale - 1) / 12 + scale * scale / 6
        var levelSigma = SIMD3<Float>(
            (0..<3).map { c in sigma[c] > 0 ? max(sigma[c] * sigma[c] - extra, 0.01).squareRoot() / scale : 0 })
        let tmp = try gpu.pool.take(level.width, level.height)
        let blurred = try gpu.pool.take(level.width, level.height)
        var horizontal: UInt32 = 0, vertical: UInt32 = 1
        try gpu.dispatch("sfBlurPass", level.width, level.height, textures: [level, tmp], bytes: [bytes(&levelSigma), bytes(&horizontal)])
        try gpu.dispatch("sfBlurPass", level.width, level.height, textures: [tmp, blurred], bytes: [bytes(&levelSigma), bytes(&vertical)])
        gpu.pool.give(tmp)
        chain.forEach { gpu.pool.give($0) }
        guard levels > 0 else { return blurred }
        let out = try gpu.pool.take(src.width, src.height)
        try gpu.dispatch("sfUpsample", out.width, out.height, textures: [blurred, out])
        gpu.pool.give(blurred)
        return out
    }
}

// MARK: Encoding helpers

/// A copy of a parameter block, padded to its stride (the size the shader's struct occupies).
private func bytes<T>(_ value: inout T) -> Data {
    var data = withUnsafeBytes(of: &value) { Data($0) }
    data.append(Data(count: MemoryLayout<T>.stride - data.count))
    return data
}

/// Encodes compute dispatches, committing a command buffer every few dispatches so other
/// GPU work (the live viewfinder) can run in between; one queue runs them in order.
/// `bytes` go to buffer indices 0, 1, …; `buffers` name their own index, which must not
/// collide with a `bytes` index.
final class Encoder {
    private let queue: MTLCommandQueue
    let pipelines: [String: MTLComputePipelineState]
    let pool: TexturePool
    private var commands: MTLCommandBuffer
    private var inBuffer = 0
    private var committed: [MTLCommandBuffer] = []
    static let dispatchesPerBuffer = 6

    init(queue: MTLCommandQueue, pipelines: [String: MTLComputePipelineState], pool: TexturePool) throws {
        guard let commands = queue.makeCommandBuffer() else { throw DevelopError.gpu("no command buffer") }
        self.queue = queue
        self.pipelines = pipelines
        self.pool = pool
        self.commands = commands
    }

    func finish() throws {
        commands.commit()
        commands.waitUntilCompleted()
        for buffer in committed + [commands] {
            if let error = buffer.error { throw DevelopError.gpu(error.localizedDescription) }
        }
    }

    func dispatch(_ name: String, _ width: Int, _ height: Int, textures: [MTLTexture],
                  bytes: [Data] = [], buffers: [(MTLBuffer, Int)] = []) throws {
        guard let pipeline = pipelines[name], let encoder = commands.makeComputeCommandEncoder() else {
            throw DevelopError.gpu("cannot encode \(name)")
        }
        encoder.setComputePipelineState(pipeline)
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        for (i, b) in bytes.enumerated() { b.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: b.count, index: i) } }
        for (buffer, index) in buffers { encoder.setBuffer(buffer, offset: 0, index: index) }
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        inBuffer += 1
        if inBuffer >= Self.dispatchesPerBuffer, let next = queue.makeCommandBuffer() {
            commands.commit()
            committed.append(commands)
            commands = next
            inBuffer = 0
        }
    }
}

/// Reuses intermediate textures within one command buffer. Metal's hazard tracking orders
/// the dispatches, so a texture can be handed out again once its last reader is encoded.
final class TexturePool {
    private let device: MTLDevice
    private let format: MTLPixelFormat
    private var free: [String: [MTLTexture]] = [:]

    init(device: MTLDevice, format: MTLPixelFormat) {
        self.device = device
        self.format = format
    }

    func take(_ w: Int, _ h: Int) throws -> MTLTexture {
        let key = "\(w)x\(h)"
        if let t = free[key]?.popLast() { return t }
        return try takeUnpooled(w, h)
    }

    func takeUnpooled(_ w: Int, _ h: Int) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw DevelopError.gpu("out of GPU memory (\(w)×\(h))") }
        return t
    }

    func give(_ t: MTLTexture) {
        free["\(t.width)x\(t.height)", default: []].append(t)
    }
}
