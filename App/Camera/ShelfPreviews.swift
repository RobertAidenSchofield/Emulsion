import CoreGraphics
import Metal
import Observation
import os

/// Live tiles for the shelf and the camera's roll strip: the current viewfinder frame
/// through each stock's look.
///
/// While the shelf is open, `run` takes the latest camera frame twice a second and renders
/// a small square tile per stock on the GPU. LUTs load progressively (a dozen per pass,
/// in shelf order) so the first tiles show at once.
@MainActor @Observable
final class ShelfPreviews {
    private(set) var images: [String: CGImage] = [:]
    private let tiles: ShelfTileRenderer?
    private let frameSource: @Sendable () -> CameraFrameSnapshot?

    init(renderer: LivePreviewRenderer?) {
        tiles = renderer.flatMap { try? ShelfTileRenderer(device: $0.device) }
        frameSource = { [renderer] in renderer?.snapshot() }
    }

    /// Tiles from another source, e.g. the photo being developed.
    init(device: MTLDevice, frameSource: @escaping @Sendable () async -> CameraFrameSnapshot?) {
        tiles = try? ShelfTileRenderer(device: device)
        asyncFrameSource = frameSource
        self.frameSource = { nil }
    }
    private var asyncFrameSource: (@Sendable () async -> CameraFrameSnapshot?)?

    /// Runs until the calling task is cancelled (the shelf closing, the strip pausing).
    func run(_ stocks: [Stock], every interval: Duration = .milliseconds(500)) async {
        guard let tiles else { return }
        var lastTexture: MTLTexture?
        while !Task.isCancelled {
            let frame: CameraFrameSnapshot?
            if let asyncFrameSource { frame = await asyncFrameSource() } else { frame = frameSource() }
            // A still photo (Develop) renders again only when it changes or films are still loading.
            if let frame, frame.texture !== lastTexture || !stocks.allSatisfy({ images[$0.id] != nil }) {
                let rendered = await tiles.render(stocks, from: frame)
                images.merge(rendered.images) { _, new in new }
                lastTexture = frame.texture
            }
            try? await Task.sleep(for: interval)
        }
    }
}

/// A camera frame held just long enough to render tiles from it.
struct CameraFrameSnapshot: @unchecked Sendable {
    let texture: MTLTexture
    let backing: AnyObject      // keeps the camera's buffer alive while the GPU reads it
    let quarterTurns: Int
    /// Increases with each camera frame (0 for stills), so live tiles redraw only new frames.
    var serial = 0
    /// Front cameras: mirror the sensor frame before rotating, as the viewfinder does.
    var mirrorSensor = false
}

/// Must match ShelfTileParams in ShelfTiles.metal.
struct ShelfTileParams {
    var cropOrigin: SIMD2<Float>
    var cropSize: SIMD2<Float>
    var quarterTurns: Int32
    var lutSize: Int32
    var mirrorSensor: Int32 = 0
}

struct TileImages: @unchecked Sendable { var images: [String: CGImage] = [:] }

actor ShelfTileRenderer {
    static let tileSize = 240
    static let newLUTsPerPass = 12

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var luts: [String: MTLTexture] = [:]
    private var outputs: [String: MTLTexture] = [:]
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    init(device: MTLDevice, library: MTLLibrary? = nil) throws {
        guard let queue = device.makeCommandQueue(),
              let function = (library ?? device.makeDefaultLibrary())?.makeFunction(name: "shelfTile") else {
            throw DevelopError.gpu("missing shelfTile kernel")
        }
        self.device = device
        self.queue = queue
        self.pipeline = try device.makeComputePipelineState(function: function)
    }

    func render(_ stocks: [Stock], from frame: CameraFrameSnapshot) -> TileImages {
        // Load a few more LUTs each pass, in shelf order.
        var budget = Self.newLUTsPerPass
        for stock in stocks where luts[stock.id] == nil && budget > 0 {
            luts[stock.id] = try? CubeLUT.loadTexture(url: stock.viewfinderLUTURL, device: device)
            budget -= 1
        }
        let ready = stocks.filter { luts[$0.id] != nil }
        guard !ready.isEmpty, let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return TileImages() }

        // Centre square of the upright frame.
        let w = Float(frame.texture.width), h = Float(frame.texture.height)
        let (uprightW, uprightH) = frame.quarterTurns % 2 == 1 ? (h, w) : (w, h)
        let side = min(uprightW, uprightH)
        var params = ShelfTileParams(
            cropOrigin: SIMD2((uprightW - side) / 2 / uprightW, (uprightH - side) / 2 / uprightH),
            cropSize: SIMD2(side / uprightW, side / uprightH),
            quarterTurns: Int32(frame.quarterTurns), lutSize: 0,
            mirrorSensor: frame.mirrorSensor ? 1 : 0)

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(frame.texture, index: 0)
        for stock in ready {
            guard let lut = luts[stock.id], let output = output(for: stock.id) else { continue }
            params.lutSize = Int32(lut.width)
            encoder.setTexture(lut, index: 1)
            encoder.setTexture(output, index: 2)
            encoder.setBytes(&params, length: MemoryLayout<ShelfTileParams>.stride, index: 0)
            encoder.dispatchThreads(MTLSize(width: Self.tileSize, height: Self.tileSize, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        _ = frame.backing  // released after the GPU is done

        var result = TileImages()
        for stock in ready {
            if let output = outputs[stock.id], let image = cgImage(output) { result.images[stock.id] = image }
        }
        return result
    }

    private func output(for id: String) -> MTLTexture? {
        if let texture = outputs[id] { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: Self.tileSize, height: Self.tileSize, mipmapped: false)
        descriptor.usage = [.shaderWrite, .shaderRead]
        descriptor.storageMode = .shared
        let texture = device.makeTexture(descriptor: descriptor)
        outputs[id] = texture
        return texture
    }

    private func cgImage(_ texture: MTLTexture) -> CGImage? {
        let size = Self.tileSize, rowBytes = size * 4
        var bytes = Data(count: rowBytes * size)
        bytes.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: rowBytes,
                             from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: Self.displayP3, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
