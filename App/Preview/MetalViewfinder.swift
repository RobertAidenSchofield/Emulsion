import AVFoundation
import AVKit
import MetalKit
import SwiftUI

/// SwiftUI wrapper for the Metal viewfinder. Also owns the rotation coordinator.
struct MetalViewfinder: UIViewRepresentable {
    let renderer: LivePreviewRenderer
    let deviceID: String?
    /// Display P3 when the camera delivers wide colour, else sRGB.
    let isWideColor: Bool
    /// Stop drawing while another tab covers the camera (the session keeps running).
    var isPaused = false
    let onCaptureAngle: (CGFloat) -> Void
    /// The preview angle for the display this view is on, and the camera's static angle for a
    /// phone held upright (port down): what the level needs to map gravity onto this display.
    var onPreviewAngle: (CGFloat) -> Void = { _ in }
    var onPortraitAngle: (CGFloat) -> Void = { _ in }
    /// iPhone Duo: true when the rear camera points at the person holding the phone (flipped open).
    var onRearFacesUser: (Bool) -> Void = { _ in }
    /// The front cameras facing the person looking at this display, best first (unique IDs).
    var onSelfieCameras: ([String]) -> Void = { _ in }

    func makeUIView(context: Context) -> ViewfinderView {
        let view = ViewfinderView(frame: .zero, device: renderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 60  // polls; the renderer draws only new camera frames
        view.delegate = renderer
        view.onCaptureAngle = onCaptureAngle
        view.onPreviewAngle = { [renderer, onPreviewAngle] in renderer.setRotation($0); onPreviewAngle($0) }
        view.onPortraitAngle = onPortraitAngle
        view.onRearFacesUser = onRearFacesUser
        view.onSelfieCameras = onSelfieCameras
        return view
    }

    func updateUIView(_ view: ViewfinderView, context: Context) {
        view.setColorSpace(wide: isWideColor)
        view.isPaused = isPaused
        view.attach(deviceID: deviceID)
        view.onRearFacesUser = onRearFacesUser
        view.onSelfieCameras = onSelfieCameras
        view.trackDirection()
    }
}

final class ViewfinderView: MTKView {
    var onCaptureAngle: ((CGFloat) -> Void)?
    var onPreviewAngle: ((CGFloat) -> Void)?
    var onPortraitAngle: ((CGFloat) -> Void)?
    var onRearFacesUser: ((Bool) -> Void)?
    var onSelfieCameras: (([String]) -> Void)?
    private var directionCoordinator: AVCaptureDeviceDirectionCoordinator?

    /// Which way the cameras face relative to the display this view is on. On iPhone Duo,
    /// flipping the open phone makes the rear camera forward-facing: a selfie with the 48 MP
    /// camera, which the viewfinder mirrors. On other iPhones the rear camera always faces away.
    /// It also says which *front* camera faces the person: on iPhone Duo the outer one when
    /// closed and the inner (under-display) one when open; "front" alone no longer says that.
    func trackDirection() {
        guard directionCoordinator == nil, window != nil else { return }
        let coordinator = AVCaptureDeviceDirectionCoordinator(
            view: self,
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTrueDepthCamera,
                          .builtInOuterUltraWideCamera, .builtInInnerUltraWideCamera]
        ) { [weak self] map in self?.report(map) }
        directionCoordinator = coordinator
        report(coordinator.deviceDirections)
    }

    private func report(_ map: AVCaptureDeviceDirectionMap) {
        let forward = map.forwardFacingDeviceDescriptors
        onRearFacesUser?(forward.contains { $0.position == .back })
        // The camera's own (physical) front cameras first: they never point away mid-shot.
        let rank: (AVCaptureDevice.DeviceType) -> Int = { type in
            switch type {
            case .builtInOuterUltraWideCamera, .builtInInnerUltraWideCamera: 0
            case .builtInTrueDepthCamera: 1
            default: 2
            }
        }
        let selfie = forward.filter { $0.position == .front }.sorted { rank($0.deviceType) < rank($1.deviceType) }
        onSelfieCameras?(selfie.map(\.uniqueID))
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        trackDirection()
    }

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
        onPortraitAngle?(coordinator.videoRotationAngleRelative(toDeviceOrientation: .portrait))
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
