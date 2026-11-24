import AVFoundation
import CoreVideo
import Metal
import MetalKit
import os

/// Receives camera frames on the video queue and draws the latest one into an MTKView.
///
/// Frame path (zero copy): CVPixelBuffer (IOSurface) → CVMetalTextureCache → MTLTexture → shader → drawable.
/// The shader applies the selected stock's 3D LUT (colour only: no grain or halation).
final class LivePreviewRenderer: NSObject, MTKViewDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Stats: Sendable {
        var cameraFPS = 0.0      // frames delivered by AVFoundation
        var drawFPS = 0.0        // frames we presented
        var droppedTotal = 0     // frames AVFoundation dropped
        var droppedLate = 0      // …because our delegate was still busy
        var droppedNoBuffers = 0 // …because the camera's buffer pool was empty (we held too many)
        var callbackMs = 0.0     // time spent in the frame callback
        var gpuMs = 0.0          // GPU time of the last frame
        var frameSize = CGSize.zero
        var firstFrameAt: CFTimeInterval?   // CACurrentMediaTime of the first camera frame
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let identityLUT: MTLTexture

    /// The active film look. Swapped from the main actor, read on every draw.
    private struct Film: @unchecked Sendable { let lut: MTLTexture; let input: LUTInput }
    private let film = OSAllocatedUnfairLock<Film?>(initialState: nil)
    private let bypass = OSAllocatedUnfairLock(initialState: false)

    /// Latest camera frame. CVMetalTexture must stay alive until the GPU is done with it.
    /// Immutable once made; the GPU only reads it, so handing it across threads is safe.
    private struct Frame: @unchecked Sendable { let texture: MTLTexture; let backing: CVMetalTexture; let serial: Int }
    private let latest = OSAllocatedUnfairLock<Frame?>(initialState: nil)
    private let rotation = OSAllocatedUnfairLock<CGFloat>(initialState: 90)
    private let statsLock = OSAllocatedUnfairLock(initialState: Stats())

    // Video-queue state.
    private var serial = 0
    private var cameraCount = 0
    private var windowStart = CACurrentMediaTime()
    // Main-thread state.
    private var lastDrawnSerial = -1
    private var drawCount = 0
    private var drawWindowStart = CACurrentMediaTime()

    init?(colorPixelFormat: MTLPixelFormat) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Viewfinder film"
        descriptor.vertexFunction = library.makeFunction(name: "viewfinderVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "viewfinderFilm")
        descriptor.colorAttachments[0].pixelFormat = colorPixelFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let identityLUT = try? CubeLUT.identity(device: device) else { return nil }

        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.textureCache = cache
        self.identityLUT = identityLUT
    }

    /// Show this LUT from the next frame on. nil shows the camera frame unchanged.
    func setFilm(lut: MTLTexture?, input: LUTInput) {
        let new = lut.map { Film(lut: $0, input: input) }
        film.withLock { $0 = new }
    }

    /// While true, skip the film look (hold-to-compare).
    func setBypass(_ on: Bool) { bypass.withLock { $0 = on } }

    /// From the rotation coordinator's horizon-level *preview* angle (0, 90, 180, 270).
    func setRotation(_ degrees: CGFloat) { rotation.withLock { $0 = degrees } }

    /// The latest camera frame and its rotation, for the shelf's live tiles. nil before the first frame.
    func snapshot() -> CameraFrameSnapshot? {
        guard let frame = latest.withLock({ $0 }) else { return nil }
        let turns = (Int((rotation.withLock { $0 } / 90).rounded()) % 4 + 4) % 4
        return CameraFrameSnapshot(texture: frame.texture, backing: frame.backing, quarterTurns: turns)
    }

    func stats() -> Stats { statsLock.withLock { $0 } }

    // MARK: Video queue

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let callbackStart = CACurrentMediaTime()
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)

        var cvTexture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTexture)
        // Evict cached textures nobody uses any more. Without this the cache keeps each
        // camera buffer for up to a second, the camera's small pool runs dry, and it
        // drops almost every frame as "out of buffers".
        CVMetalTextureCacheFlush(textureCache, 0)
        guard let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return }

        serial += 1
        if serial == 1 {
            let now = CACurrentMediaTime()
            statsLock.withLock { $0.firstFrameAt = now }
        }
        let frame = Frame(texture: texture, backing: cvTexture, serial: serial)
        latest.withLock { $0 = frame }

        cameraCount += 1
        let now = CACurrentMediaTime()
        if now - windowStart >= 1 {
            let fps = Double(cameraCount) / (now - windowStart)
            let callbackMs = (CACurrentMediaTime() - callbackStart) * 1000
            statsLock.withLock {
                $0.cameraFPS = fps
                $0.frameSize = CGSize(width: width, height: height)
                $0.callbackMs = callbackMs
            }
            cameraCount = 0
            windowStart = now
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = sampleBuffer.attachments[.droppedFrameReason]?.value as? String
        statsLock.withLock {
            $0.droppedTotal += 1
            if reason == (kCMSampleBufferDroppedFrameReason_FrameWasLate as String) { $0.droppedLate += 1 }
            if reason == (kCMSampleBufferDroppedFrameReason_OutOfBuffers as String) { $0.droppedNoBuffers += 1 }
        }
    }

    // MARK: Main thread (MTKView display link)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        // The display link runs faster than the camera; only draw new frames.
        guard let frame = latest.withLock({ $0 }), frame.serial != lastDrawnSerial else { return }
        lastDrawnSerial = frame.serial

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }

        var uniforms = Self.uniforms(
            frame: CGSize(width: frame.texture.width, height: frame.texture.height),
            drawable: view.drawableSize,
            rotationDegrees: rotation.withLock { $0 }
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewfinderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(frame.texture, index: 0)
        let film = film.withLock { $0 }
        let lut = film?.lut ?? identityLUT
        var filmUniforms = FilmUniforms(
            lutSize: Int32(lut.width),
            lutInput: film?.input.rawValue ?? LUTInput.displayP3.rawValue,
            bypass: (film == nil || bypass.withLock { $0 }) ? 1 : 0
        )
        encoder.setFragmentTexture(lut, index: 1)
        encoder.setFragmentBytes(&filmUniforms, length: MemoryLayout<FilmUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commands.addCompletedHandler { [weak self, frame] buffer in
            _ = frame  // keep the camera buffer alive until the GPU finishes
            let ms = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            self?.statsLock.withLock { $0.gpuMs = ms }
        }
        commands.present(drawable)
        commands.commit()

        drawCount += 1
        let now = CACurrentMediaTime()
        if now - drawWindowStart >= 1 {
            let fps = Double(drawCount) / (now - drawWindowStart)
            statsLock.withLock { $0.drawFPS = fps }
            drawCount = 0
            drawWindowStart = now
        }
    }

    /// Aspect-fit the (rotated) camera frame inside the drawable.
    private static func uniforms(frame: CGSize, drawable: CGSize, rotationDegrees: CGFloat) -> ViewfinderUniforms {
        let quarterTurns = Int32((Int((rotationDegrees / 90).rounded()) % 4 + 4) % 4)
        let rotated = quarterTurns % 2 == 1 ? CGSize(width: frame.height, height: frame.width) : frame
        guard rotated.width > 0, rotated.height > 0, drawable.width > 0, drawable.height > 0 else {
            return ViewfinderUniforms(scale: SIMD2(1, 1), quarterTurns: quarterTurns)
        }
        let contentAspect = rotated.width / rotated.height
        let viewAspect = drawable.width / drawable.height
        let scale = contentAspect > viewAspect
            ? SIMD2<Float>(1, Float(viewAspect / contentAspect))
            : SIMD2<Float>(Float(contentAspect / viewAspect), 1)
        return ViewfinderUniforms(scale: scale, quarterTurns: quarterTurns)
    }
}

/// Must match `FilmUniforms` in Viewfinder.metal.
struct FilmUniforms {
    var lutSize: Int32
    var lutInput: Int32
    var bypass: Int32
}

/// Must match `ViewfinderUniforms` in Viewfinder.metal.
struct ViewfinderUniforms {
    var scale: SIMD2<Float>
    var quarterTurns: Int32
}
