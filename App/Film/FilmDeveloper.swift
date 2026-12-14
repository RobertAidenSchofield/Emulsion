import CoreImage
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers
import Vision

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

/// What gets developed: a camera RAW (scene-linear), or a finished image such as a photo
/// in the library (display-referred; linearised and used like the viewfinder, gain 1).
enum FilmSource: Hashable, Sendable {
    case raw(URL)
    case image(URL, orientation: Int32)

    var key: String {
        switch self {
        case .raw(let url): "raw|\(url.path)"
        case .image(let url, let orientation): "image|\(url.path)|\(orientation)"
        }
    }
}

/// How a shot is developed; saved in its recipe.
struct DevelopSettings: Sendable, Equatable {
    /// spektrafilm's center-weighted meter (mid-grey to 0.184) instead of the camera's exposure.
    var autoExposure = true
    /// Exposure change on top of the meter, in stops (Develop screen slider).
    var exposureEV = 0.0
    /// Grain pattern; a new one per capture, kept fixed while editing so the slider doesn't shimmer.
    var grainSeed = UInt32.random(in: .min ... .max)
    /// RAW white balance shift, −1…1 (≈ ∓40 mired): positive is warmer.
    var warmth = 0.0
    /// Darkroom and emulsion settings (spectral engine only).
    var look = FilmLook.neutral
    /// Centre square crop (shots taken with the iPhone Duo waist-level finder, 6×6).
    var squareCrop = false
    /// The editor's crop, light, colour and effects, applied to the print after the film.
    var edit = PhotoEdit.neutral
}

struct DevelopPreview: @unchecked Sendable {
    let image: CGImage
    /// The developed negative (spectral films, when asked for).
    var negative: CGImage? = nil
    let meterEV: Double
    let engine: String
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

enum ExportImageFormat: String, Sendable {
    case jpeg
    case tiff16
}

struct ExportMetadata: Sendable {
    let stockName: String
    let recipeSummary: String
    let capturedAt: Date
    let sourceURL: URL?
}

struct ExportRenderResult: Sendable {
    let data: Data
    let width: Int
    let height: Int
    let utTypeIdentifier: String
    let fileExtension: String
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

    /// The spectral render keeps several full-size float textures; above this it decodes smaller
    /// (24 MP in the app; less in the Photos extension, which has much less memory).
    let spectralMaxPixels: Int

    private static let ap1Linear = CGColorSpace(name: CGColorSpace.acescgLinear)!
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// - Parameters:
    ///   - library: holds `filmDevelop` (the app's default library on iOS).
    ///   - lutURL: where to find a stock's capture LUT (the app bundle by default).
    init(device: MTLDevice, library: MTLLibrary,
         lutURL: @escaping @Sendable (Stock) -> URL? = { $0.captureLUTURL },
         spectralDirectory: @escaping @Sendable (Stock) -> URL? = {
             FilmResources.url("Spectral")?.appending(path: $0.id)
         },
         spectralMaxPixels: Int = 24_000_000) throws {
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
        self.spectralMaxPixels = spectralMaxPixels
        // Half-float, linear working space: keeps scene values above 1.0.
        self.context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            // Background work: let the live viewfinder win the GPU.
            .priorityRequestLow: true,
        ])
    }

    /// Pre-downloads Core Image RAW 9 on-demand Neural Engine demosaic/denoise models in the background.
    static func prepareRAW9Resources(timeout: TimeInterval = 30) async {
        if #available(iOS 27.2, macOS 27.2, *) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                _ = CIRAWFilter.downloadAllResources(timeout: timeout) { _ in
                    continuation.resume()
                }
            }
        }
    }

    /// Develops and writes the JPEG to `output`, all off the main thread.
    func develop(rawAt url: URL, stock: Stock, settings: DevelopSettings = .init(), writingTo output: URL) async throws -> DevelopResult {
        let result = try await develop(rawAt: url, stock: stock, settings: settings)
        try result.jpeg.write(to: output, options: .atomic)
        return result
    }

    func develop(rawAt url: URL, stock: Stock, settings: DevelopSettings = .init(), quality: Double = 0.92) async throws -> DevelopResult {
        try await develop(.raw(url), stock: stock, settings: settings, quality: quality)
    }

    func preview(rawAt url: URL, stock: Stock, settings: DevelopSettings, maxPixels: Int = 2_500_000) async throws -> DevelopPreview {
        try await preview(.raw(url), stock: stock, settings: settings, maxPixels: maxPixels)
    }

    /// Full-resolution render to JPEG (the spectral engine caps the decode at `spectralMaxPixels`).
    /// - Parameter outputSize: scale the result to this size (the Photos extension renders the
    ///   spectral engine smaller than the photo, but must hand back a full-size image).
    func develop(_ source: FilmSource, stock: Stock, settings: DevelopSettings = .init(), quality: Double = 0.92,
                 outputSize: CGSize? = nil) async throws -> DevelopResult {
        let start = Date()
        let film = try await renderFilm(source, stock: stock, settings: settings, maxPixels: nil, cacheScene: false)
        var image = PhotoEditRenderer.apply(settings.edit, to: film.image)
        if let outputSize, abs(outputSize.width - image.extent.width) > 1 {
            let scale = outputSize.width / image.extent.width
            image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale, kCIInputAspectRatioKey: (outputSize.height / outputSize.width) / (image.extent.height / image.extent.width),
            ])
        }
        guard let jpeg = context.jpegRepresentation(
                of: image, colorSpace: Self.displayP3,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]) else {
            throw DevelopError.gpu("JPEG encoding failed")
        }
        return DevelopResult(jpeg: jpeg, autoExposureEV: film.meterEV, width: Int(image.extent.width), height: Int(image.extent.height),
                             decoderVersion: film.decoderVersion, seconds: Date().timeIntervalSince(start), engine: film.engine)
    }

    /// Full export pipeline: renders from the GPU half-float film pipeline directly into either
    /// JPEG or genuine 16-bit Display P3 lossless TIFF (`CIFormat.RGBA16`), optionally scaled to
    /// `maxLongEdge`, with optional EXIF/IPTC/TIFF film-recipe metadata injection (or stripped when nil).
    func export(_ source: FilmSource, stock: Stock, settings: DevelopSettings = .init(),
                format: ExportImageFormat, maxLongEdge: CGFloat? = nil, quality: Double = 0.94,
                metadata: ExportMetadata? = nil) async throws -> ExportRenderResult {
        let film = try await renderFilm(source, stock: stock, settings: settings, maxPixels: nil, cacheScene: false)
        var image = PhotoEditRenderer.apply(settings.edit, to: film.image)
        if let maxLongEdge {
            let longest = max(image.extent.width, image.extent.height)
            if longest > maxLongEdge + 1 {
                let scale = maxLongEdge / longest
                image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scale,
                    kCIInputAspectRatioKey: 1.0,
                ])
            }
        }
        let width = Int(image.extent.width.rounded())
        let height = Int(image.extent.height.rounded())

        let rawData: Data
        let utType: UTType
        let fileExt: String
        switch format {
        case .tiff16:
            guard let tiff = context.tiffRepresentation(of: image, format: .RGBA16, colorSpace: Self.displayP3) else {
                throw DevelopError.gpu("16-bit TIFF encoding failed")
            }
            rawData = tiff
            utType = .tiff
            fileExt = "tiff"
        case .jpeg:
            guard let jpeg = context.jpegRepresentation(
                of: image,
                colorSpace: Self.displayP3,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
            ) else {
                throw DevelopError.gpu("JPEG encoding failed")
            }
            rawData = jpeg
            utType = .jpeg
            fileExt = "jpg"
        }

        let finalData: Data
        if let metadata {
            finalData = Self.embedMetadata(metadata, into: rawData, utType: utType) ?? rawData
        } else {
            finalData = rawData
        }

        return ExportRenderResult(
            data: finalData,
            width: width,
            height: height,
            utTypeIdentifier: utType.identifier,
            fileExtension: fileExt
        )
    }

    /// Losslessly copies encoded image bytes into a destination with source EXIF/GPS preserved
    /// plus Emulsion's film stock and recipe tags (TIFF ImageDescription/Software, EXIF UserComment, IPTC Caption).
    private static func embedMetadata(_ metadata: ExportMetadata, into imageData: Data, utType: UTType) -> Data? {
        guard let imgSource = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, utType.identifier as CFString, 1, nil) else { return nil }

        var props: [CFString: Any] = [:]
        if let sourceURL = metadata.sourceURL,
           let origSource = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let origProps = CGImageSourceCopyPropertiesAtIndex(origSource, 0, nil) as? [CFString: Any] {
            if let exif = origProps[kCGImagePropertyExifDictionary] { props[kCGImagePropertyExifDictionary] = exif }
            if let gps = origProps[kCGImagePropertyGPSDictionary] { props[kCGImagePropertyGPSDictionary] = gps }
            if let tiff = origProps[kCGImagePropertyTIFFDictionary] { props[kCGImagePropertyTIFFDictionary] = tiff }
        }

        let description = "Emulsion · \(metadata.stockName) · \(metadata.recipeSummary)"

        var tiffDict = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiffDict[kCGImagePropertyTIFFSoftware] = "Emulsion"
        tiffDict[kCGImagePropertyTIFFImageDescription] = description
        tiffDict.removeValue(forKey: kCGImagePropertyTIFFOrientation)
        props[kCGImagePropertyTIFFDictionary] = tiffDict

        var exifDict = (props[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]
        exifDict[kCGImagePropertyExifUserComment] = description
        props[kCGImagePropertyExifDictionary] = exifDict

        var iptcDict = (props[kCGImagePropertyIPTCDictionary] as? [CFString: Any]) ?? [:]
        iptcDict[kCGImagePropertyIPTCCaptionAbstract] = description
        iptcDict[kCGImagePropertyIPTCKeywords] = ["Emulsion", metadata.stockName]
        props[kCGImagePropertyIPTCDictionary] = iptcDict

        var error: Unmanaged<CFError>?
        let ok = CGImageDestinationCopyImageSource(dest, imgSource, props as CFDictionary, &error)
        return ok ? (outData as Data) : nil
    }

    /// Screen-sized render for the Develop screen. The decoded RAW is cached, so changing the
    /// stock or exposure only reruns the film simulation.
    /// - Parameter uncropped: the whole turned and straightened picture (the crop tool draws its frame over it).
    func preview(_ source: FilmSource, stock: Stock, settings: DevelopSettings, maxPixels: Int = 2_500_000,
                 withNegative: Bool = false, uncropped: Bool = false) async throws -> DevelopPreview {
        // The film render is cached: moving an editor slider reruns only the edit, not the film.
        var filmSettings = settings
        filmSettings.edit = .neutral
        let key = "\(source.key)|\(stock.id)|\(maxPixels)|\(withNegative)|\(String(describing: filmSettings))"
        let film: FilmImage
        if let cached = previewFilm, cached.key == key {
            film = cached.film
        } else {
            let fresh = try await renderFilm(source, stock: stock, settings: filmSettings, maxPixels: maxPixels, cacheScene: true,
                                             keepNegative: withNegative)
            film = try materialised(fresh)
            previewFilm = (key, film)
        }
        let print = PhotoEditRenderer.apply(settings.edit, to: film.image, includeCrop: !uncropped)
        guard let image = context.createCGImage(print, from: print.extent, format: .RGBA8,
                                                colorSpace: Self.displayP3) else {
            throw DevelopError.gpu("preview render failed")
        }
        var preview = DevelopPreview(image: image, meterEV: film.meterEV, engine: film.engine)
        if let negative = film.negative.map({ PhotoEditRenderer.geometry(settings.edit, $0, includeCrop: !uncropped) }) {
            preview.negative = context.createCGImage(negative, from: negative.extent, format: .RGBA8, colorSpace: Self.displayP3)
        }
        return preview
    }

    private var previewFilm: (key: String, film: FilmImage)?

    /// Renders the film once into its own half-float bitmap, so the cached print doesn't depend on
    /// GPU buffers the next render reuses.
    private func materialised(_ film: FilmImage) throws -> FilmImage {
        func copy(_ image: CIImage) throws -> CIImage {
            guard let cg = context.createCGImage(image, from: image.extent, format: .RGBAh, colorSpace: Self.displayP3) else {
                throw DevelopError.gpu("preview render failed")
            }
            return CIImage(cgImage: cg)
        }
        var out = film
        out.image = try copy(film.image)
        out.negative = try film.negative.map(copy)
        return out
    }

    /// The cached photo without film, display-encoded (Develop's hold to compare).
    func neutralPreview(exposureEV: Double) throws -> CGImage? {
        guard let scene = previewScene,
              let image = CIImage(mtlTexture: scene.texture, options: [.colorSpace: Self.ap1Linear]) else { return nil }
        let adjusted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposureEV])
        return context.createCGImage(adjusted, from: adjusted.extent, format: .RGBA8, colorSpace: Self.displayP3)
    }

    /// Forget the cached RAW (leaving the Develop screen).
    func releasePreview() { previewScene = nil; neutralThumbnail = nil; previewFilm = nil }

    /// The previewed photo without film, display-encoded Display P3, about 512 px: what the
    /// shelf's tiles run through each stock's LUT so they show this photo (Develop screen).
    func neutralPreviewFrame(exposureEV: Double, longSide: Int = 512) throws -> CameraFrameSnapshot? {
        guard let scene = previewScene else { return nil }
        if let cached = neutralThumbnail, cached.ev == exposureEV { return cached.frame }
        let src = scene.texture
        let scale = Double(longSide) / Double(max(src.width, src.height))
        guard let image = CIImage(mtlTexture: src, options: [.colorSpace: Self.ap1Linear]) else { return nil }
        let small = image.transformed(by: .init(scaleX: scale, y: scale))
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposureEV])
        let w = max(Int(small.extent.width), 1), h = max(Int(small.extent.height), 1)
        let texture = try makeTexture(.bgra8Unorm, w, h, [.shaderRead, .shaderWrite])
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = Self.displayP3
        destination.isFlipped = true   // Core Image is bottom-up; the tile kernel reads row 0 as the top
        try context.startTask(toRender: small, from: small.extent, to: destination, at: .zero).waitUntilCompleted()
        let frame = CameraFrameSnapshot(texture: texture, backing: texture, quarterTurns: 0)
        neutralThumbnail = (exposureEV, frame)
        return frame
    }
    private var neutralThumbnail: (ev: Double, frame: CameraFrameSnapshot)?

    // MARK: Film render (shared by develop and preview)

    private struct DecodedScene {
        let key: String
        let texture: MTLTexture   // linear AP1, rgba16Float
        let meterEV: Double       // spektrafilm center-weighted meter, used when autoExposure is on
        let decoderVersion: String
    }
    private var previewScene: DecodedScene?

    private struct FilmImage {
        var image: CIImage
        var negative: CIImage? = nil
        let meterEV: Double
        let engine: String
        let width: Int
        let height: Int
        let decoderVersion: String
    }

    private func renderFilm(_ source: FilmSource, stock: Stock, settings: DevelopSettings, maxPixels: Int?,
                            cacheScene: Bool, keepNegative: Bool = false) async throws -> FilmImage {
        var negative: CIImage?
        let spectralStock = spectral != nil ? spectralData(for: stock) : nil
        // Same decode for both engines when previewing, so switching stocks reuses it.
        let limit = maxPixels ?? (spectralStock != nil ? spectralMaxPixels : nil)
        let scene = try await decodedScene(source, maxPixels: limit, warmth: settings.warmth, cache: cacheScene)
        let sceneTexture = scene.texture
        let ev = (settings.autoExposure ? scene.meterEV : 0) + settings.exposureEV
        let width = sceneTexture.width, height = sceneTexture.height

        let print: CIImage?
        let engine: String
        if let spectralStock, let spectral {
            // spektrafilm sizes its effects on a 35 mm frame: µm per pixel = 35 000 / long side.
            var options = SpectralRenderOptions(pixelMicrons: 35_000 / Float(max(width, height)))
            options.exposureGain = Float(pow(2, ev))
            options.grainSeed = settings.grainSeed
            options.grainAmount = Float(settings.look.grain)
            options.halationAmount = Float(settings.look.halation)
            let stock = looked(spectralStock, stock.id, settings.look)
            let (out, taps) = try spectral.render(scene: sceneTexture, stock: stock, options: options, keepTaps: keepNegative)
            if keepNegative, let density = taps.grainedDensity {
                negative = CIImage(mtlTexture: try spectral.negative(density: density, stock: stock),
                                   options: [.colorSpace: Self.displayP3])
            }
            print = CIImage(mtlTexture: out, options: [.colorSpace: Self.displayP3])
            engine = "spectral"
        } else {
            print = CIImage(mtlTexture: try lutRender(sceneTexture, stock: stock, ev: ev, look: settings.look,
                                                      seed: settings.grainSeed),
                            options: [.colorSpace: Self.displayP3])
            engine = "LUT"
        }
        // Both engines output Display P3, display-encoded.
        guard var print else { throw DevelopError.gpu("no output image") }
        var size = (width, height)
        if settings.squareCrop {
            let e = print.extent, side = min(e.width, e.height)
            print = print.cropped(to: CGRect(x: e.midX - side / 2, y: e.midY - side / 2, width: side, height: side).integral)
            print = print.transformed(by: .init(translationX: -print.extent.minX, y: -print.extent.minY))
            size = (Int(print.extent.width), Int(print.extent.height))
        }
        if settings.squareCrop, var n = negative {
            let e = n.extent, side = min(e.width, e.height)
            n = n.cropped(to: CGRect(x: e.midX - side / 2, y: e.midY - side / 2, width: side, height: side).integral)
            negative = n.transformed(by: .init(translationX: -n.extent.minX, y: -n.extent.minY))
        }
        return FilmImage(image: print, negative: negative, meterEV: settings.autoExposure ? scene.meterEV : 0, engine: engine,
                         width: size.0, height: size.1, decoderVersion: scene.decoderVersion)
    }

    private func decodedScene(_ source: FilmSource, maxPixels: Int?, warmth: Double, cache: Bool) async throws -> DecodedScene {
        let key = "\(source.key)|\(maxPixels ?? 0)|\(warmth)"
        if cache, let cached = previewScene, cached.key == key { return cached }
        let (scene, version) = switch source {
        case .raw(let url): try await decodeSceneLinear(url, maxPixels: maxPixels, warmth: warmth)
        case .image(let url, let orientation): try decodeImageLinear(url, orientation: orientation, maxPixels: maxPixels, warmth: warmth)
        }
        let meterEV = measureAutoExposureEV(scene)
        let texture = try makeTexture(.rgba16Float, Int(scene.extent.width), Int(scene.extent.height), [.shaderRead, .shaderWrite])
        // CIRAWFilter output → linear AP1 floats in a Metal texture. Wait for Core Image to
        // finish: it may tile large images over its own command buffers, and the film
        // kernels must not read the texture before every tile is written.
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = Self.ap1Linear
        do {
            try context.startTask(toRender: scene, from: scene.extent, to: destination, at: .zero).waitUntilCompleted()
        } catch {
            throw DevelopError.gpu("RAW render: \(error.localizedDescription)")
        }
        let decoded = DecodedScene(key: key, texture: texture, meterEV: meterEV, decoderVersion: version)
        if cache { previewScene = decoded }
        return decoded
    }

    /// M4.1 path: ACEScct + the stock's capture LUT, in bands of rows.
    /// The LUT engine's film: the stock's capture LUT (colour), with grain, halation and the Lab's
    /// print exposure and filtration added around it. The spectral engine models these from the
    /// film's data; here they are approximations sized like it (a 35 mm frame, spektrafilm's
    /// halation spread), so the Effects and Lab sliders work on every film:
    /// - print exposure and Y/M filtration become exposure before the film (more print exposure
    ///   darkens; more yellow filtration prints bluer, more magenta greener, as in the darkroom);
    /// - halation: part of the light scatters back from the film base, red most (neutral on B&W);
    /// - grain: noise in log exposure, clumps a few µm across, coarser for grainier films.
    private func lutRender(_ sceneTexture: MTLTexture, stock: Stock, ev: Double, look: FilmLook,
                           seed: UInt32) throws -> MTLTexture {
        let lut = try captureLUT(for: stock)
        let width = sceneTexture.width, height = sceneTexture.height
        let printTexture = try makeTexture(.rgba8Unorm, width, height, [.shaderRead, .shaderWrite])
        let micronsPerPixel = 35_000 / Double(max(width, height))
        let bw = stock.channel == "bw"

        // Print-side changes, in scene stops: a negative's γ ≈ 0.6 makes a stop on the paper
        // ≈ 1.7 stops on the film, and 10 CC (0.1 density) on a paper layer ≈ 0.55 stop there.
        let printed = !stock.scanFilm
        let printEV = -look.printExposureEV * (printed ? 1.7 : 1)
        let blueEV = bw ? 0 : look.yellowCC * 0.055, greenEV = bw ? 0 : look.magentaCC * 0.055
        let gain = SIMD4<Float>(Float(pow(2, ev + printEV)), Float(pow(2, ev + printEV + greenEV)),
                                Float(pow(2, ev + printEV + blueEV)), 1)

        // Halation (spektrafilm: ~65 µm spread, strength 0.015–0.08 red, a third of that green).
        let halation: SIMD4<Float> = (bw ? SIMD4(0.012, 0.012, 0.012, 0) : SIMD4(0.035, 0.012, 0, 0)) * Float(look.halation)
        let scatter = try halation.x > 0
            ? scatterTexture(sceneTexture, sigmaPixels: 70 / micronsPerPixel)
            : makeTexture(.rgba16Float, 1, 1, [.shaderRead])

        // Grain: catalogue grain scale 1–3 → clump size and spread per clump.
        let scale = min(max(stock.scales?.grain ?? 2, 1), 3)
        let clumpMicrons = [8.0, 11.0, 15.0][scale - 1]
        let stopsPerClump = [0.07, 0.11, 0.17][scale - 1]
        let cell = clumpMicrons / micronsPerPixel
        // Pixels bigger than a clump average several: the spread falls with their size.
        let grainStops = stopsPerClump * min(cell, 1) * look.grain

        var params = LUTFilmParams(gain: gain, halation: halation, grainStops: Float(grainStops),
                                   grainCell: Float(cell), grainChroma: bw ? 0 : 0.3, seed: seed)
        // Film LUT in bands of rows, one command buffer each: the viewfinder's frames can
        // be scheduled between bands instead of waiting for the whole 12–48 MP image.
        var lutSize = Int32(lut.width)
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
            encoder.setTexture(scatter, index: 3)
            encoder.setBytes(&lutSize, length: MemoryLayout<Int32>.size, index: 0)
            encoder.setBytes(&params, length: MemoryLayout<LUTFilmParams>.stride, index: 1)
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

    /// The scene blurred by `sigmaPixels`, at a fraction of its size (the blur is wide, so a few
    /// pixels per σ is plenty, and a full-size float copy of a 48 MP frame would be 400 MB).
    /// The film kernel samples it with linear filtering.
    private func scatterTexture(_ scene: MTLTexture, sigmaPixels: Double) throws -> MTLTexture {
        guard let image = CIImage(mtlTexture: scene, options: [.colorSpace: Self.ap1Linear]) else {
            throw DevelopError.gpu("halation source")
        }
        let shrink = min(1, 3 / max(sigmaPixels, 1))
        let small = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: shrink,
                                                                                 kCIInputAspectRatioKey: 1])
        let extent = small.extent.integral
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: sigmaPixels * shrink).cropped(to: extent)
        let w = max(Int(extent.width), 1), h = max(Int(extent.height), 1)
        let texture = try makeTexture(.rgba16Float, w, h, [.shaderRead, .shaderWrite])
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = Self.ap1Linear
        try context.startTask(toRender: blurred, from: extent, to: destination, at: .zero).waitUntilCompleted()
        return texture
    }

    /// The stock with a look applied, cached by look (rebuilding tables is cheap but not free).
    private var lookedStocks: [String: SpectralStockFull] = [:]
    private func looked(_ stock: SpectralStockFull, _ id: String, _ look: FilmLook) -> SpectralStockFull {
        guard look != .neutral else { return stock }
        let key = "\(id)|\(look.hashValue)"
        if let cached = lookedStocks[key] { return cached }
        let result = stock.applying(look, device: device)
        if lookedStocks.count > 8 { lookedStocks.removeAll() }
        lookedStocks[key] = result
        return result
    }

    /// Whether this stock renders with the spectral engine.
    func hasSpectralData(_ stock: Stock) -> Bool { spectral != nil && spectralData(for: stock) != nil }

    /// Viewfinder LUT baked on the device from the spectral model with `look`, so the live
    /// preview matches what the shutter renders (33³, Display P3 in and out, exposure gain 1
    /// as for the shelf's viewfinder LUTs). nil for stocks without spectral data.
    func bakeViewfinderLUT(for stock: Stock, look: FilmLook, size: Int = 33) throws -> SendableTexture? {
        guard let spectral, let data = spectralData(for: stock) else { return nil }
        // Grid of Display P3 encoded values → linear AP1 (Bradford D65 → D60).
        let p3ToAP1 = simd_double3x3(rows: [
            SIMD3(0.735797914, 0.2121664853, 0.0520356007),
            SIMD3(0.047179885, 0.9380457009, 0.0147744141),
            SIMD3(0.0035636646, 0.0411418856, 0.9552944497),
        ])
        func decode(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let w = size * size, h = size
        var grid = [Float](repeating: 1, count: w * h * 4)
        for i in 0..<(size * size * size) {
            let rgb = SIMD3(Double(i % size), Double((i / size) % size), Double(i / (size * size))) / Double(size - 1)
            let ap1 = p3ToAP1 * SIMD3(decode(rgb.x), decode(rgb.y), decode(rgb.z))
            grid[i * 4] = Float(ap1.x); grid[i * 4 + 1] = Float(ap1.y); grid[i * 4 + 2] = Float(ap1.z)
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead]
        guard let input = device.makeTexture(descriptor: d) else { throw DevelopError.gpu("bake allocation") }
        input.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: grid, bytesPerRow: w * 16)

        var options = SpectralRenderOptions(pixelMicrons: 1, grain: false, format: .rgba32Float)
        options.halation = false
        options.couplerDiffusion = false
        options.unsharp = false
        let (out, _) = try spectral.render(scene: input, stock: looked(data, stock.id, look), options: options)

        // Read back and build the 3D texture (red fastest, matching the grid order).
        guard let buffer = device.makeBuffer(length: w * h * 16, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            throw DevelopError.gpu("bake readback")
        }
        blit.copy(from: out, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(), sourceSize: .init(width: w, height: h, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: w * 16, destinationBytesPerImage: w * h * 16)
        blit.endEncoding(); commands.commit(); commands.waitUntilCompleted()
        let px = buffer.contents().bindMemory(to: Float.self, capacity: w * h * 4)
        var rgb = [Float](repeating: 0, count: size * size * size * 3)
        for i in 0..<(size * size * size) { for c in 0..<3 { rgb[i * 3 + c] = min(max(px[i * 4 + c], 0), 1) } }
        return SendableTexture(try CubeLUT.makeTexture(size: size, rgb: rgb, device: device, label: "baked \(stock.id)"))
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

    /// A finished (display-referred) image, upright, at most `maxPixels`. Core Image linearises
    /// it when rendering into the linear-AP1 texture. Warmth is a white-balance shift here
    /// (there is no RAW white balance to change): ±1 ≈ ∓40 mired from 6500 K.
    private func decodeImageLinear(_ url: URL, orientation: Int32, maxPixels: Int?, warmth: Double) throws -> (CIImage, String) {
        guard var image = CIImage(contentsOf: url) else { throw DevelopError.unreadableRAW }
        image = image.oriented(forExifOrientation: orientation)
        image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
        let area = image.extent.width * image.extent.height
        if let maxPixels, area > CGFloat(maxPixels) {
            image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: (CGFloat(maxPixels) / area).squareRoot(), kCIInputAspectRatioKey: 1,
            ])
            image = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        if warmth != 0 {
            let target = 1e6 / (1e6 / 6500 + warmth * 40)   // lower target kelvin = warmer
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: target, y: 0),
            ])
        }
        return (image, "image")
    }

    /// Prefers Core Image RAW 9 (Neural Engine joint demosaic/denoise, downloading its on-demand
    /// model if needed) when supported by the file, then falls back to Apple's default decoder and
    /// older versions if a version fails or produces non-finite values.
    private func decodeSceneLinear(_ url: URL, maxPixels: Int? = nil, warmth: Double = 0) async throws -> (CIImage, String) {
        guard let probe = CIRAWFilter(imageURL: url) else { throw DevelopError.unreadableRAW }
        let supported = probe.supportedDecoderVersions
        var candidates: [CIRAWDecoderVersion?] = []
        if #available(iOS 27.0, macOS 27.0, *) {
            for v in [CIRAWDecoderVersion.version9, .version9DNG] where supported.contains(v) {
                candidates.append(v)
            }
        }
        candidates.append(nil)
        for v in supported.sorted(by: { $0.rawValue > $1.rawValue }) where !candidates.contains(v) {
            candidates.append(v)
        }
        for version in candidates {
            guard let raw = CIRAWFilter(imageURL: url) else { continue }
            if let version { raw.decoderVersion = version }
            if #available(iOS 27.0, macOS 27.0, *),
               raw.decoderVersion == .version9 || raw.decoderVersion == .version9DNG {
                let ready = await downloadRAWResources(for: raw, timeout: 15)
                if !ready { continue }
            }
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
            if warmth != 0 {
                // Warmer = tell the decoder the light was bluer: lower mired, higher kelvin.
                let mired = 1e6 / Double(raw.neutralTemperature)
                raw.neutralTemperature = Float(1e6 / max(mired - warmth * 40, 20))
            }
            if let image = raw.outputImage, isFinite(image) {
                return (image, raw.decoderVersion.rawValue)
            }
        }
        throw DevelopError.noDecoderOutput
    }

    @available(iOS 27.0, macOS 27.0, *)
    private func downloadRAWResources(for raw: CIRAWFilter, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            _ = raw.downloadResources(timeout: timeout) { error in
                continuation.resume(returning: error == nil)
            }
        }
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
        guard ev.isFinite else { return 0 }
        return ev + faceCorrection(image, pixels: pixels, width: w, height: h, centerEV: ev)
    }

    /// Faces in the frame pull the meter towards them, gently: half the difference between the
    /// faces' own exposure and the centre-weighted one, at most +1 EV brighter or 0.5 EV darker.
    /// That rescues a backlit face without metering every skin tone to the same grey (which would
    /// wash out darker skin), and leaves frames without faces exactly as spektrafilm meters them.
    private func faceCorrection(_ image: CIImage, pixels: [Float], width w: Int, height h: Int, centerEV: Double) -> Double {
        let small = downscaled(image, longSide: 512)
        guard let cg = context.createCGImage(small, from: small.extent, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return 0 }
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cg).perform([request])
        let faces = (request.results ?? []).filter { $0.confidence > 0.6 && $0.boundingBox.width > 0.04 }
        guard !faces.isEmpty else { return 0 }
        // Mean luminance inside the faces (the inner 60% of each box: skin, not hair or background).
        var sum = 0.0, count = 0.0
        for face in faces {
            let b = face.boundingBox.insetBy(dx: face.boundingBox.width * 0.2, dy: face.boundingBox.height * 0.2)
            // Vision is bottom-up; the pixel rows are top-down.
            let x0 = Int(b.minX * Double(w)), x1 = Int(b.maxX * Double(w))
            let y0 = Int((1 - b.maxY) * Double(h)), y1 = Int((1 - b.minY) * Double(h))
            for y in max(y0, 0)..<min(max(y1, y0 + 1), h) {
                for x in max(x0, 0)..<min(max(x1, x0 + 1), w) {
                    let i = (y * w + x) * 4
                    sum += 0.2722287168 * Double(pixels[i]) + 0.6740817658 * Double(pixels[i + 1]) + 0.0536895174 * Double(pixels[i + 2])
                    count += 1
                }
            }
        }
        guard count > 0, sum > 0 else { return 0 }
        let faceEV = -log2(sum / count / 0.184)
        guard faceEV.isFinite else { return 0 }
        return min(max((faceEV - centerEV) * 0.5, -0.5), 1.0)
    }

    /// Small linear-AP1 RGBA float copy of the image, row 0 = top.
    private func smallAP1(_ image: CIImage, longSide: CGFloat) -> ([Float], Int, Int) {
        let small = downscaled(image, longSide: longSide)
        let w = max(Int(small.extent.width), 1), h = max(Int(small.extent.height), 1)
        var pixels = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &pixels, rowBytes: w * 16,
                       bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                       format: .RGBAf, colorSpace: Self.ap1Linear)
        return (pixels, w, h)
    }

    /// Filtered downscale (a plain affine transform point-samples, so small bright lights
    /// made the meter depend on the decode size: +1.6 vs +2.6 EV for the same photo).
    /// Halve until close, then a final filtered step: one large reduction is not reliable.
    private func downscaled(_ image: CIImage, longSide: CGFloat) -> CIImage {
        var small = image
        while max(small.extent.width, small.extent.height) > 2 * longSide {
            small = small.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 0.5, kCIInputAspectRatioKey: 1])
        }
        let scale = longSide / max(small.extent.width, small.extent.height)
        return small.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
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

/// An immutable GPU texture handed across actors.
struct SendableTexture: @unchecked Sendable {
    let texture: MTLTexture
    init(_ texture: MTLTexture) { self.texture = texture }
}

/// FilmDevelop.metal's LUTFilmParams (same layout: two float4s, then four 4-byte fields).
struct LUTFilmParams {
    var gain: SIMD4<Float>
    var halation: SIMD4<Float>
    var grainStops: Float
    var grainCell: Float
    var grainChroma: Float
    var seed: UInt32
}
