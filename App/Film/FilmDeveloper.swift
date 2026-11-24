import CoreImage
import Foundation
import ImageIO
import Metal

enum DevelopError: LocalizedError {
    case unreadableRAW, noDecoderOutput, gpu(String)
    var errorDescription: String? {
        switch self {
        case .unreadableRAW: "Couldn't open the RAW file."
        case .noDecoderOutput: "The RAW decoder returned no usable image."
        case .gpu(let why): "Film render failed: \(why)"
        }
    }
}

struct DevelopResult: Sendable {
    let jpeg: Data
    /// Exposure change applied before the film (spektrafilm's center-weighted meter), 0 if off.
    let autoExposureEV: Double
    let width: Int
    let height: Int
    let decoderVersion: String
    let seconds: Double
    /// "spectral" (full spektrafilm render with grain and halation) or "LUT" (colour only).
    let engine: String
}

/// Full-resolution film render of a captured RAW.
///
/// DNG → CIRAWFilter (scene-linear, no Apple tone curve) → linear AP1 texture, then either
///  - spectral (M4.2), for stocks with exported spektrafilm tables: the full simulation
///    with scatter, halation, DIR coupler diffusion and grain; or
///  - LUT (M4.1), for every other stock: ACEScct encode + the stock's capture LUT (colour only).
/// → Display P3 JPEG. Runs on its own actor so shooting never waits for developing.
actor FilmDeveloper {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let context: CIContext
    private var luts: [String: MTLTexture] = [:]
    private let lutURL: @Sendable (Stock) -> URL?
    private let spectral: SpectralRenderer?
    private let spectralDirectory: @Sendable (Stock) -> URL?
    private var spectralStocks: [String: SpectralStockFull] = [:]

    /// The spectral render keeps several full-size float textures; above this it decodes smaller.
    static let spectralMaxPixels = 24_000_000

    private static let ap1Linear = CGColorSpace(name: CGColorSpace.acescgLinear)!
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// - Parameters:
    ///   - library: holds `filmDevelop` (the app's default library on iOS).
    ///   - lutURL: where to find a stock's capture LUT (the app bundle by default).
    init(device: MTLDevice, library: MTLLibrary,
         lutURL: @escaping @Sendable (Stock) -> URL? = { $0.captureLUTURL },
         spectralDirectory: @escaping @Sendable (Stock) -> URL? = {
             Bundle.main.url(forResource: "Spectral", withExtension: nil)?.appending(path: $0.id)
         }) throws {
        guard let queue = device.makeCommandQueue(),
              let function = library.makeFunction(name: "filmDevelop") else {
            throw DevelopError.gpu("missing filmDevelop kernel")
        }
        self.device = device
        self.queue = queue
        self.pipeline = try device.makeComputePipelineState(function: function)
        self.lutURL = lutURL
        self.spectral = try? SpectralRenderer(device: device, library: library)
        self.spectralDirectory = spectralDirectory
        // Half-float, linear working space: keeps scene values above 1.0.
        self.context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            // Background work: let the live viewfinder win the GPU.
            .priorityRequestLow: true,
        ])
    }

    /// - Parameter autoExposure: meter the frame like spektrafilm (center-weighted, mid-grey
    ///   to 0.184) instead of trusting the camera's exposure.
    /// Develops and writes the JPEG to `output`, all off the main thread.
    func develop(rawAt url: URL, stock: Stock, autoExposure: Bool = true, writingTo output: URL) throws -> DevelopResult {
        let result = try develop(rawAt: url, stock: stock, autoExposure: autoExposure)
        try result.jpeg.write(to: output, options: .atomic)
        return result
    }

    func develop(rawAt url: URL, stock: Stock, autoExposure: Bool = true, quality: Double = 0.92) throws -> DevelopResult {
        let start = Date()
        let spectralStock = spectral != nil ? spectralData(for: stock) : nil
        let (scene, version) = try decodeSceneLinear(url, maxPixels: spectralStock != nil ? Self.spectralMaxPixels : nil)
        let ev = autoExposure ? measureAutoExposureEV(scene) : 0

        let width = Int(scene.extent.width), height = Int(scene.extent.height)
        let sceneTexture = try makeTexture(.rgba16Float, width, height, [.shaderRead, .shaderWrite])

        // CIRAWFilter output → linear AP1 floats in a Metal texture. Wait for Core Image to
        // finish: it may tile large images over its own command buffers, and the film
        // kernel must not read the texture before every tile is written.
        let destination = CIRenderDestination(mtlTexture: sceneTexture, commandBuffer: nil)
        destination.colorSpace = Self.ap1Linear
        do {
            try context.startTask(toRender: scene, from: scene.extent, to: destination, at: .zero)
                .waitUntilCompleted()
        } catch {
            throw DevelopError.gpu("RAW render: \(error.localizedDescription)")
        }

        let print: CIImage?
        let engine: String
        if let spectralStock, let spectral {
            // spektrafilm sizes its effects on a 35 mm frame: µm per pixel = 35 000 / long side.
            var options = SpectralRenderOptions(pixelMicrons: 35_000 / Float(max(width, height)))
            options.exposureGain = Float(pow(2, ev))
            options.grainSeed = UInt32.random(in: .min ... .max)
            let (out, _) = try spectral.render(scene: sceneTexture, stock: spectralStock, options: options)
            print = CIImage(mtlTexture: out, options: [.colorSpace: Self.displayP3])
            engine = "spectral"
        } else {
            print = CIImage(mtlTexture: try lutRender(sceneTexture, stock: stock, ev: ev), options: [.colorSpace: Self.displayP3])
            engine = "LUT"
        }

        // Both engines output Display P3, display-encoded.
        guard let print,
              let jpeg = context.jpegRepresentation(
                of: print, colorSpace: Self.displayP3,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]) else {
            throw DevelopError.gpu("JPEG encoding failed")
        }
        return DevelopResult(jpeg: jpeg, autoExposureEV: ev, width: width, height: height, decoderVersion: version,
                             seconds: Date().timeIntervalSince(start), engine: engine)
    }

    /// M4.1 path: ACEScct + the stock's capture LUT, in bands of rows.
    private func lutRender(_ sceneTexture: MTLTexture, stock: Stock, ev: Double) throws -> MTLTexture {
        let lut = try captureLUT(for: stock)
        let width = sceneTexture.width, height = sceneTexture.height
        let printTexture = try makeTexture(.rgba8Unorm, width, height, [.shaderRead, .shaderWrite])
        // Film LUT in bands of rows, one command buffer each: the viewfinder's frames can
        // be scheduled between bands instead of waiting for the whole 12–48 MP image.
        var lutSize = Int32(lut.width)
        var gain = Float(pow(2, ev))
        let bandHeight = 256
        var last: MTLCommandBuffer?
        for top in stride(from: 0, to: height, by: bandHeight) {
            guard let commands = queue.makeCommandBuffer(),
                  let encoder = commands.makeComputeCommandEncoder() else { throw DevelopError.gpu("no command buffer") }
            var rowOffset = UInt32(top)
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(sceneTexture, index: 0)
            encoder.setTexture(lut, index: 1)
            encoder.setTexture(printTexture, index: 2)
            encoder.setBytes(&lutSize, length: MemoryLayout<Int32>.size, index: 0)
            encoder.setBytes(&gain, length: MemoryLayout<Float>.size, index: 1)
            encoder.setBytes(&rowOffset, length: MemoryLayout<UInt32>.size, index: 2)
            encoder.dispatchThreads(MTLSize(width: width, height: min(bandHeight, height - top), depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            commands.commit()
            last = commands
        }
        // One queue executes in order, so the last band finishing means all have.
        last?.waitUntilCompleted()
        let commands = last
        if let error = commands?.error { throw DevelopError.gpu(error.localizedDescription) }
        return printTexture
    }

    /// Exported spektrafilm tables for this stock, if the app has them.
    private func spectralData(for stock: Stock) -> SpectralStockFull? {
        if let cached = spectralStocks[stock.id] { return cached }
        guard let dir = spectralDirectory(stock), FileManager.default.fileExists(atPath: dir.appending(path: "manifest.json").path),
              let data = try? SpectralStockFull(directory: dir, device: device) else { return nil }
        spectralStocks[stock.id] = data
        return data
    }

    // MARK: RAW decode

    /// Newest decoder first; fall back if it returns nothing or non-finite values (as Negs does).
    private func decodeSceneLinear(_ url: URL, maxPixels: Int? = nil) throws -> (CIImage, String) {
        guard let probe = CIRAWFilter(imageURL: url) else { throw DevelopError.unreadableRAW }
        let versions = probe.supportedDecoderVersions.sorted { $0.rawValue > $1.rawValue }
        for version in versions.isEmpty ? [probe.decoderVersion] : versions {
            guard let raw = CIRAWFilter(imageURL: url) else { continue }
            raw.decoderVersion = version
            let native = raw.nativeSize.width * raw.nativeSize.height
            if let maxPixels, native > CGFloat(maxPixels) {
                raw.scaleFactor = Float((CGFloat(maxPixels) / native).squareRoot())
            }
            // Scene-linear: keep Apple's baseline exposure (matches the viewfinder's
            // auto-exposure), drop every look/tone step.
            raw.boostAmount = 0
            raw.shadowBias = 0
            raw.localToneMapAmount = 0
            raw.isGamutMappingEnabled = false
            if let image = raw.outputImage, isFinite(image) {
                return (image, version.rawValue)
            }
        }
        throw DevelopError.noDecoderOutput
    }

    /// Cheap check on a small downscaled copy.
    private func isFinite(_ image: CIImage) -> Bool {
        let (pixels, _, _) = smallAP1(image, longSide: 64)
        return pixels.allSatisfy(\.isFinite) && pixels.contains { $0 > 0 }
    }

    /// Port of spektrafilm `measure_autoexposure_ev(method="center_weighted")`:
    /// Gaussian weights (σ = 0.2 of the long edge) on luminance Y, mid-grey → 0.184.
    private func measureAutoExposureEV(_ image: CIImage) -> Double {
        let (pixels, w, h) = smallAP1(image, longSide: 256)
        let longSide = Double(max(w, h)), sigma = 0.2
        var weighted = 0.0, total = 0.0
        for y in 0..<h {
            // Long edge spans [-0.5, 0.5]; the short edge proportionally less.
            let ny = (Double(y) / Double(h) - 0.5) * Double(h) / longSide
            for x in 0..<w {
                let nx = (Double(x) / Double(w) - 0.5) * Double(w) / longSide
                let weight = exp(-(nx * nx + ny * ny) / (2 * sigma * sigma))
                let i = (y * w + x) * 4
                // Luminance of linear AP1 (ACEScg → XYZ, Y row).
                let lum = 0.2722287168 * Double(pixels[i]) + 0.6740817658 * Double(pixels[i + 1])
                        + 0.0536895174 * Double(pixels[i + 2])
                weighted += weight * lum
                total += weight
            }
        }
        let exposure = weighted / max(total, 1e-12) / 0.184
        let ev = -log2(exposure)
        return ev.isFinite ? ev : 0
    }

    /// Small linear-AP1 RGBA float copy of the image, row 0 = top.
    private func smallAP1(_ image: CIImage, longSide: CGFloat) -> ([Float], Int, Int) {
        let scale = longSide / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: .init(scaleX: scale, y: scale))
        let w = max(Int(small.extent.width), 1), h = max(Int(small.extent.height), 1)
        var pixels = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &pixels, rowBytes: w * 16,
                       bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                       format: .RGBAf, colorSpace: Self.ap1Linear)
        return (pixels, w, h)
    }

    // MARK: Resources

    private func captureLUT(for stock: Stock) throws -> MTLTexture {
        if let cached = luts[stock.id] { return cached }
        let texture = try CubeLUT.loadTexture(url: lutURL(stock), device: device)
        luts[stock.id] = texture
        return texture
    }

    private func makeTexture(_ format: MTLPixelFormat, _ width: Int, _ height: Int,
                             _ usage: MTLTextureUsage) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw DevelopError.gpu("out of GPU memory for \(width)×\(height)")
        }
        return texture
    }
}
