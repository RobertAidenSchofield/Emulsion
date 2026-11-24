import AVFoundation
import MetalKit
import SwiftUI

/// SwiftUI wrapper for the Metal viewfinder. Also owns the rotation coordinator.
struct MetalViewfinder: UIViewRepresentable {
    let renderer: LivePreviewRenderer
    let deviceID: String?
    /// Display P3 when the camera delivers wide colour, else sRGB.
    let isWideColor: Bool
    let onCaptureAngle: (CGFloat) -> Void

    func makeUIView(context: Context) -> ViewfinderView {
        let view = ViewfinderView(frame: .zero, device: renderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 60  // polls; the renderer draws only new camera frames
        view.delegate = renderer
        view.onCaptureAngle = onCaptureAngle
        view.onPreviewAngle = { [renderer] in renderer.setRotation($0) }
        return view
    }

    func updateUIView(_ view: ViewfinderView, context: Context) {
        view.setColorSpace(wide: isWideColor)
        view.attach(deviceID: deviceID)
    }
}

final class ViewfinderView: MTKView {
    var onCaptureAngle: ((CGFloat) -> Void)?
    var onPreviewAngle: ((CGFloat) -> Void)?

    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var observations: [NSKeyValueObservation] = []
    private var attachedID: String?

    /// Camera frames are display-encoded; tag the layer with the matching space so
    /// the system shows them as-is (P3 frames on a P3 screen need no conversion).
    func setColorSpace(wide: Bool) {
        guard let layer = layer as? CAMetalLayer else { return }
        layer.colorspace = CGColorSpace(name: wide ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
    }

    /// Keeps the viewfinder and captures upright, including when the app moves
    /// between iPhone Duo's outer and inner displays. Passing this view's layer
    /// lets the coordinator compute the preview angle for the display it is on.
    func attach(deviceID: String?) {
        guard let deviceID, deviceID != attachedID,
              let device = AVCaptureDevice(uniqueID: deviceID) else { return }
        attachedID = deviceID

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        self.coordinator = coordinator
        observations = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] c, _ in
                let angle = c.videoRotationAngleForHorizonLevelPreview
                Task { @MainActor in self?.onPreviewAngle?(angle) }
            },
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] c, _ in
                let angle = c.videoRotationAngleForHorizonLevelCapture
                Task { @MainActor in self?.onCaptureAngle?(angle) }
            },
        ]
    }
}
