import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Live film tiles drawn straight to the screen: the shelf, the camera's roll chips and the
/// suggestions. Each tile on screen is its own small Metal layer; one display link, at up to
/// 30 fps, runs every visible tile's LUT over the newest camera frame in a single command buffer
/// and presents them. Nothing is read back to the CPU and SwiftUI never re-renders for a new
/// frame, so the shelf scrolls smoothly and its tiles move like the viewfinder.
///
/// Off-screen tiles cost nothing: a lazy grid only builds the rows near the screen, and rows
/// that are built but scrolled away are skipped. LUTs load off the main thread the first time a
/// tile shows them, and stay loaded.
@MainActor
final class LiveTiles {
    private let renderer: LivePreviewRenderer
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var tiles: [ObjectIdentifier: LiveTileView] = [:]
    private var luts: [String: MTLTexture] = [:]
    private var loading: Set<String> = []
    private var link: CADisplayLink?
    private var lastSerial = -1

    init?(renderer: LivePreviewRenderer?) {
        guard let renderer, let queue = renderer.device.makeCommandQueue(),
              let function = renderer.device.makeDefaultLibrary()?.makeFunction(name: "shelfTile"),
              let pipeline = try? renderer.device.makeComputePipelineState(function: function) else { return nil }
        self.renderer = renderer
        self.device = renderer.device
        self.queue = queue
        self.pipeline = pipeline
    }

    fileprivate func add(_ tile: LiveTileView) {
        tiles[ObjectIdentifier(tile)] = tile
        tile.needsFrame = true
        if link == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)   // keep drawing while scrolling
            self.link = link
        }
    }

    fileprivate func remove(_ tile: LiveTileView) {
        tiles[ObjectIdentifier(tile)] = nil
        if tiles.isEmpty { link?.invalidate(); link = nil; lastSerial = -1 }
    }

    private func lut(_ stock: Stock) -> MTLTexture? {
        if let lut = luts[stock.id] { return lut }
        guard !loading.contains(stock.id) else { return nil }
        loading.insert(stock.id)
        let url = stock.viewfinderLUTURL, device = device, id = stock.id
        Task.detached(priority: .userInitiated) {
            let texture = (try? CubeLUT.loadTexture(url: url, device: device)).map(SendableTexture.init)
            await MainActor.run {
                self.loading.remove(id)
                if let texture { self.luts[id] = texture.texture }
                for tile in self.tiles.values where tile.stock?.id == id { tile.needsFrame = true }
            }
        }
        return nil
    }

    @objc private func tick() {
        guard let frame = renderer.snapshot() else { return }
        let newFrame = frame.serial != lastSerial
        var drawn = false
        var commands: MTLCommandBuffer?
        for tile in tiles.values {
            guard tile.isActive, !tile.inFlight, newFrame || tile.needsFrame, tile.isOnScreen,
                  let stock = tile.stock, let lut = lut(stock) else { continue }
            let layer = tile.metalLayer
            guard layer.drawableSize.width >= 1, let drawable = layer.nextDrawable() else { continue }
            if commands == nil { commands = queue.makeCommandBuffer() }
            guard let commands, let encoder = commands.makeComputeCommandEncoder() else { continue }
            var params = Self.params(frame: frame, tile: layer.drawableSize, lutSize: lut.width)
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(frame.texture, index: 0)
            encoder.setTexture(lut, index: 1)
            encoder.setTexture(drawable.texture, index: 2)
            encoder.setBytes(&params, length: MemoryLayout<ShelfTileParams>.stride, index: 0)
            encoder.dispatchThreads(MTLSize(width: drawable.texture.width, height: drawable.texture.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            commands.present(drawable)
            tile.inFlight = true
            tile.needsFrame = false
            drawn = true
        }
        guard drawn, let commands else { return }
        // Capture the whole (Sendable) snapshot so the camera buffer stays alive until the GPU is done.
        commands.addCompletedHandler { [weak self] _ in
            _ = frame.backing
            Task { @MainActor in self?.tiles.values.forEach { $0.inFlight = false } }
        }
        commands.commit()
        lastSerial = frame.serial
    }

    /// Centre crop of the upright frame with the tile's own aspect ratio (fill).
    private static func params(frame: CameraFrameSnapshot, tile: CGSize, lutSize: Int) -> ShelfTileParams {
        let w = Float(frame.texture.width), h = Float(frame.texture.height)
        let (uw, uh) = frame.quarterTurns % 2 == 1 ? (h, w) : (w, h)
        let tileAspect = Float(tile.width / tile.height), frameAspect = uw / uh
        let size = frameAspect > tileAspect ? SIMD2(tileAspect / frameAspect, 1) : SIMD2(1, frameAspect / tileAspect)
        return ShelfTileParams(cropOrigin: (SIMD2(1, 1) - size) / 2, cropSize: size,
                               quarterTurns: Int32(frame.quarterTurns), lutSize: Int32(lutSize),
                               mirrorSensor: frame.mirrorSensor ? 1 : 0)
    }
}

/// One live tile. Shows the surface colour until its LUT and the first frame are in.
struct LiveTile: UIViewRepresentable {
    let hub: LiveTiles
    let stock: Stock
    /// False pauses it (the camera's chips while another tab covers the camera).
    var isActive = true

    func makeUIView(context: Context) -> LiveTileView { LiveTileView(hub: hub) }

    func updateUIView(_ view: LiveTileView, context: Context) {
        if view.stock?.id != stock.id { view.stock = stock; view.needsFrame = true }
        if view.isActive != isActive { view.isActive = isActive; view.needsFrame = true }
    }
}

final class LiveTileView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private weak var hub: LiveTiles?
    var stock: Stock?
    var isActive = true
    var needsFrame = true
    var inFlight = false

    init(hub: LiveTiles) {
        self.hub = hub
        super.init(frame: .zero)
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false          // the tile kernel writes the drawable directly
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        metalLayer.isOpaque = true
        backgroundColor = UIColor(Em.surfaceRaised)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { hub?.add(self) } else { hub?.remove(self) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Tiles are small; 2× is sharp enough and keeps each one cheap.
        let scale = min(traitCollection.displayScale, 2)
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if metalLayer.drawableSize != size {
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = size
            needsFrame = true
        }
    }

    /// Built by the lazy grid but scrolled out of sight.
    var isOnScreen: Bool {
        guard let window, !isHidden, alpha > 0 else { return false }
        return convert(bounds, to: window).intersects(window.bounds)
    }
}
