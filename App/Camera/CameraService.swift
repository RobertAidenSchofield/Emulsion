import AVFoundation
import os

/// The two RAW pipelines iPhone offers.
/// - `bayer`: the sensor's mosaic data, no Apple processing. Single frame,
///   so it is noisier in low light, but it is the most "raw" input for film simulation.
/// - `proRAW`: Apple's multi-frame fusion, demosaiced but still scene-referred
///   (a "Linear DNG"). Cleaner and larger, only on devices that support it.
enum RawKind: String, CaseIterable, Sendable {
    case proRAW = "ProRAW"
    case bayer = "RAW"

    /// Short tag used in filenames.
    var fileTag: String { self == .proRAW ? "PRORAW" : "BAYER" }
}

extension AVCaptureColorSpace {
    var label: String {
        switch self {
        case .sRGB: "sRGB"
        case .P3_D65: "P3"
        case .HLG_BT2020: "HLG"
        case .appleLog: "Log"
        case .appleLog2: "Log2"
        @unknown default: "?\(rawValue)"
        }
    }
}

enum CameraError: LocalizedError {
    case accessDenied, noCamera, noFrontCamera, cannotAdd, noRaw, unavailable(RawKind), noData
    case frontRefused([String])

    var errorDescription: String? {
        switch self {
        case .accessDenied: "Camera access is off. Turn it on in Settings › Emulsion."
        case .noCamera: "No rear camera found."
        case .noFrontCamera: "No front camera found."
        case .frontRefused(let names): "The front camera wouldn't start (tried \(names.joined(separator: ", ")))."
        case .cannotAdd: "Could not set up the camera."
        case .noRaw: "This camera can't capture RAW."
        case .unavailable(let kind): "\(kind.rawValue) isn't available on this camera."
        case .noData: "The camera returned no RAW data."
        }
    }
}

/// The rear lenses the camera offers (design: ".5×" / "1×").
enum Lens: String, CaseIterable, Sendable {
    case ultraWide = ".5×"
    case wide = "1×"

    var deviceType: AVCaptureDevice.DeviceType { self == .wide ? .builtInWideAngleCamera : .builtInUltraWideCamera }
}

enum FlashSetting: String, CaseIterable, Sendable {
    case off, auto, on
    var mode: AVCaptureDevice.FlashMode { switch self { case .off: .off; case .auto: .auto; case .on: .on } }
    var symbol: String { switch self { case .off: "bolt.slash"; case .auto: "bolt.badge.automatic"; case .on: "bolt" } }
}

/// What the camera is exposing right now (viewfinder readout: ISO, shutter speed).
struct ExposureReadout: Sendable, Equatable {
    var iso: Float
    var seconds: Double
    var bias: Float
    /// How far the camera's meter says the picture is from a good exposure, in stops: what
    /// manual mode's meter shows (0 = the camera would expose it like this).
    var offset: Float = 0
    /// What this camera can do: the ranges the manual dials offer.
    var isoRange: ClosedRange<Float> = 25...3200
    var secondsRange: ClosedRange<Double> = (1.0 / 8000)...1
}

/// Manual exposure: both set, as on a film camera; nil = the camera's auto-exposure.
struct ManualExposure: Sendable, Equatable, Codable {
    var iso: Float
    var seconds: Double
}

struct CameraInfo: Sendable {
    let deviceID: String
    let lens: Lens
    let lenses: [Lens]
    /// The front camera: no RAW, shots are processed HEIF developed like a library photo.
    var isFront = false
    /// Colour space of the viewfinder frames (P3 when wide colour is on).
    let activeColorSpace: AVCaptureColorSpace
    /// Colour spaces the active (photo) format offers. HLG here is a candidate for M3.
    let supportedColorSpaces: [AVCaptureColorSpace]
    /// RAW pipelines this camera supports, ProRAW first.
    let availableKinds: [RawKind]
    let maxDimensions: CMVideoDimensions
    /// The camera follows iPhone Duo opening and closing by itself (the virtual front camera, or
    /// any camera on other iPhones). False only for a physical inner or outer camera.
    var followsFold = true
}

struct RawCapture: Sendable {
    let data: Data
    let kind: RawKind
    /// Size the camera actually delivered (may be smaller than requested).
    let dimensions: CMVideoDimensions
}

/// Owns the capture session. All AVFoundation configuration happens on this actor.
private let log = Logger(subsystem: "dev.emulsion.Emulsion", category: "camera")

actor CameraService {
    /// Read by the preview layer on the main actor; only configured here.
    nonisolated(unsafe) let session = AVCaptureSession()

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "emulsion.viewfinder", qos: .userInteractive)
    private var rawFormats: [RawKind: OSType] = [:]
    private var inFlight: [Int64: RawCaptureDelegate] = [:]
    private var device: AVCaptureDevice?
    private var input: AVCaptureDeviceInput?
    private var flash = FlashSetting.off

    /// - Parameter frameDelegate: receives viewfinder frames on a dedicated queue.
    func start(frameDelegate: any AVCaptureVideoDataOutputSampleBufferDelegate & Sendable) async throws -> CameraInfo {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw CameraError.accessDenied }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.noCamera
        }

        session.beginConfiguration()
        session.sessionPreset = .photo
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            throw CameraError.cannotAdd
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        self.device = device
        self.input = input

        // Viewfinder frames: 8-bit BGRA, which Metal reads directly (zero copy).
        // Late frames are dropped rather than queued, so the preview never lags.
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        // Screen-sized frames, not sensor-sized: the viewfinder never needs more.
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = true
        videoOutput.setSampleBufferDelegate(frameDelegate, queue: videoQueue)
        guard session.canAddOutput(videoOutput) else {
            session.commitConfiguration()
            throw CameraError.cannotAdd
        }
        session.addOutput(videoOutput)

        // Largest still size the sensor supports (48 MP on the Fusion camera).
        if let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) {
            photoOutput.maxPhotoDimensions = largest
        }
        // Must be set up front; ProRAW captures ask for .quality, Bayer for .speed.
        photoOutput.maxPhotoQualityPrioritization = .quality
        // Enabling ProRAW *adds* its formats after the Bayer ones, so both stay
        // available and switching between them needs no reconfiguration.
        // It is a lengthy pipeline change, so do it before startRunning().
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
        }
        // The rotation coordinator handles orientation. (Compensation never applies to RAW anyway.)
        if photoOutput.isCameraSensorOrientationCompensationSupported {
            photoOutput.isCameraSensorOrientationCompensationEnabled = false
        }
        unmirrorViewfinderFeed()
        session.commitConfiguration()
        refreshRawFormats()
        session.startRunning()
        return info(for: device, lens: .wide)
    }

    /// Viewfinder frames always arrive unmirrored, in the sensor's native orientation. AVFoundation
    /// mirrors front-camera video by default, but it flips the *sensor's* landscape frame, which
    /// once rotated 90° for the screen is a top-to-bottom flip; with the renderer's own selfie
    /// mirror on top, the picture came out upside down. The renderer does the one mirror, on screen.
    /// The same for rotation: the renderer turns each frame by the rotation coordinator's angle,
    /// which assumes the sensor's native orientation, so the feed itself must not be turned (a
    /// camera that arrives with a default angle would show 90° off).
    private func unmirrorViewfinderFeed() {
        guard let connection = videoOutput.connection(with: .video) else { return }
        feedAngleFound = connection.videoRotationAngle
        if connection.videoRotationAngle != 0, connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        guard connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = false
    }

    /// The feed's rotation before `unmirrorViewfinderFeed` reset it (diagnostics).
    private var feedAngleFound: CGFloat = 0

    /// One line on the live camera, for the switch log: name, type, format, aspect, feed angle.
    var diagnostics: String {
        guard let device else { return "no camera" }
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let aspect = device.dynamicAspectRatio?.rawValue ?? "-"
        return "\(device.localizedName) [\(device.deviceType.rawValue.replacingOccurrences(of: "AVCaptureDeviceTypeBuiltIn", with: ""))] \(dims.width)×\(dims.height) aspect \(aspect) feed \(Int(feedAngleFound))° preset \(session.sessionPreset.rawValue.replacingOccurrences(of: "AVCaptureSessionPreset", with: ""))"
    }

    /// Switches between the rear wide and ultra-wide cameras (both shoot RAW), or to the
    /// front camera (preferring the forward-facing cameras reported by the direction coordinator,
    /// then the virtual front camera and any other front device as fallbacks).
    func switchLens(to lens: Lens, front: Bool = false, preferredFrontIDs: [String] = []) throws -> CameraInfo {
        let candidates: [AVCaptureDevice]
        if front {
            candidates = Self.frontCameras(preferredIDs: preferredFrontIDs)
            guard !candidates.isEmpty else { throw CameraError.noFrontCamera }
        } else {
            guard let rear = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back) else { throw CameraError.noCamera }
            candidates = [rear]
        }
        var refused: [String] = []
        for device in candidates {
            if (try? use(device)) == true {
                var result = info(for: device, lens: lens)
                result.isFront = front
                result.followsFold = ![.builtInOuterUltraWideCamera, .builtInInnerUltraWideCamera].contains(device.deviceType)
                return result
            }
            refused.append(device.localizedName)
        }
        throw front ? CameraError.frontRefused(refused) : CameraError.cannotAdd
    }

    /// Swaps the session's camera. False (and the old camera kept) if the session won't take it.
    /// The preset comes from what the camera says it supports (.photo on the rear cameras, its own
    /// format on iPhone Duo's square front cameras), not from trial and error. ProRAW and the
    /// photo size are set after the commit, when the output knows the new camera's formats:
    /// set inside the configuration they read the old camera's, and coming back from the front
    /// camera left ProRAW off (no RAW, so no shutter).
    private func use(_ device: AVCaptureDevice) throws -> Bool {
        guard let current = input else { throw CameraError.cannotAdd }
        let next = try AVCaptureDeviceInput(device: device)
        let isRear = device.position == .back
        let preset: AVCaptureSession.Preset = device.supportsSessionPreset(.photo) ? .photo : .inputPriority
        session.beginConfiguration()
        session.removeInput(current)
        // Always disable ProRAW before swapping camera inputs; rear cameras re-enable it after
        // commitConfiguration() once photoOutput knows the new lens's supported RAW formats.
        if photoOutput.isAppleProRAWEnabled { photoOutput.isAppleProRAWEnabled = false }
        if session.sessionPreset != preset, session.canSetSessionPreset(preset) { session.sessionPreset = preset }
        if !session.canAddInput(next) { session.sessionPreset = .inputPriority }
        guard session.canAddInput(next) else {
            log.error("Session refused \(device.localizedName, privacy: .public) (\(device.deviceType.rawValue, privacy: .public))")
            session.sessionPreset = current.device.supportsSessionPreset(.photo) ? .photo : .inputPriority
            session.addInput(current)
            session.commitConfiguration()
            if current.device.position == .back { enableProRAW() }
            return false
        }
        session.addInput(next)
        if !isRear { useSquareSensor(device) }
        if let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) {
            photoOutput.maxPhotoDimensions = largest
        }
        if photoOutput.isCameraSensorOrientationCompensationSupported {
            photoOutput.isCameraSensorOrientationCompensationEnabled = false
        }
        unmirrorViewfinderFeed()
        session.commitConfiguration()
        if isRear {
            enableProRAW()
            if let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) {
                photoOutput.maxPhotoDimensions = largest
            }
        }
        if !session.isRunning { session.startRunning() }
        self.device = device
        self.input = next
        refreshRawFormats()
        log.info("Camera now \(device.localizedName, privacy: .public) (\(device.deviceType.rawValue, privacy: .public)), preset \(self.session.sessionPreset.rawValue, privacy: .public), running \(self.session.isRunning)")
        return true
    }

    /// The square front sensor as the Camera app (and SpektraCam) uses it: its full smart-framing
    /// format, framed 4:3 portrait. What the preset picks is a 16:9 video format, and with no
    /// aspect ratio set the frames' shape didn't match the rotation angle.
    private func useSquareSensor(_ device: AVCaptureDevice) {
        func area(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        let square = device.formats.filter { $0.isSmartFramingSupported && $0.supportedDynamicAspectRatios.count > 1 }
        guard let format = square.max(by: { area($0) < area($1) }), (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if session.sessionPreset != .inputPriority, session.canSetSessionPreset(.inputPriority) {
            session.sessionPreset = .inputPriority
        }
        device.activeFormat = format
        if let portrait = format.supportedDynamicAspectRatios.first(where: { $0.rawValue.hasSuffix("4x3") }) {
            device.setDynamicAspectRatio(portrait) { _, _ in }
        }
    }

    /// ProRAW on (rear cameras), once the session has the camera: a pipeline change of its own.
    private func enableProRAW() {
        guard photoOutput.isAppleProRAWSupported, !photoOutput.isAppleProRAWEnabled else { return }
        session.beginConfiguration()
        photoOutput.isAppleProRAWEnabled = true
        session.commitConfiguration()
    }

    /// The session's last runtime error (it stops the camera), for the flip check.
    private(set) var runtimeError: String?
    private var runtimeObserver: (any NSObjectProtocol)?

    func watchRuntimeErrors() {
        guard runtimeObserver == nil else { return }
        runtimeObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] note in
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown error"
            log.error("Session runtime error: \(message, privacy: .public)")
            Task { await self?.noteRuntimeError(message) }
        }
    }

    private func noteRuntimeError(_ message: String) { runtimeError = message }
    func clearRuntimeError() { runtimeError = nil }
    var isRunning: Bool { session.isRunning }
    var currentCameraName: String { device?.localizedName ?? "none" }

    /// Front cameras, best first: the forward-facing cameras from the direction coordinator
    /// (outer when Duo is closed, inner when open), then the virtual front camera, then any other
    /// front device the phone reports.
    private static func frontCameras(preferredIDs: [String] = []) -> [AVCaptureDevice] {
        var ordered: [AVCaptureDevice] = []
        for id in preferredIDs {
            if let d = AVCaptureDevice(uniqueID: id),
               !ordered.contains(where: { $0.uniqueID == d.uniqueID }) {
                ordered.append(d)
            }
        }
        let virtual = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera], mediaType: .video, position: .front
        ).devices.first
        if let virtual, !ordered.contains(where: { $0.uniqueID == virtual.uniqueID }) {
            ordered.append(virtual)
        }
        let all = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTrueDepthCamera,
                          .builtInOuterUltraWideCamera, .builtInInnerUltraWideCamera],
            mediaType: .video, position: .front
        ).devices
        if let preferred = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
           !ordered.contains(where: { $0.uniqueID == preferred.uniqueID }) { ordered.append(preferred) }
        for d in all where !ordered.contains(where: { $0.uniqueID == d.uniqueID }) { ordered.append(d) }
        return ordered
    }

    /// A processed HEIF (front camera, which has no RAW).
    func captureProcessed(rotationAngle: CGFloat) async throws -> RawCapture {
        let codec: [String: Any] = photoOutput.availablePhotoCodecTypes.contains(.hevc)
            ? [AVVideoCodecKey: AVVideoCodecType.hevc] : [AVVideoCodecKey: AVVideoCodecType.jpeg]
        let settings = AVCapturePhotoSettings(format: codec)
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        if photoOutput.supportedFlashModes.contains(flash.mode) { settings.flashMode = flash.mode }
        if let connection = photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(rotationAngle) {
            connection.videoRotationAngle = rotationAngle
        }
        let id = settings.uniqueID
        defer { inFlight[id] = nil }
        let (data, dimensions) = try await withCheckedThrowingContinuation { continuation in
            let delegate = RawCaptureDelegate(continuation: continuation, wantRaw: false)
            inFlight[id] = delegate
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
        return RawCapture(data: data, kind: .bayer, dimensions: dimensions)
    }

    func setFlash(_ setting: FlashSetting) { flash = setting }

    /// Exposure compensation, in stops (moves the camera's auto-exposure; the RAW follows).
    func setExposureBias(_ ev: Float) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        device.setExposureTargetBias(min(max(ev, device.minExposureTargetBias), device.maxExposureTargetBias))
        device.unlockForConfiguration()
    }

    /// Manual mode, or nil for the camera's auto-exposure. Values are clamped to what the
    /// current camera can do (each lens and the front camera have their own ranges).
    private(set) var manual: ManualExposure?

    func setManualExposure(_ manual: ManualExposure?) {
        self.manual = manual
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if let manual, device.isExposureModeSupported(.custom) {
            let format = device.activeFormat
            let iso = min(max(manual.iso, format.minISO), format.maxISO)
            let seconds = min(max(manual.seconds, format.minExposureDuration.seconds), format.maxExposureDuration.seconds)
            device.setExposureModeCustom(duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000), iso: iso)
        } else if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
    }

    /// AE/AF lock where they are now (the lock button), without moving the focus point.
    func lockFocusAndExposure() {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
        if manual == nil, device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
        device.isSubjectAreaChangeMonitoringEnabled = false
        if let subjectAreaObserver { NotificationCenter.default.removeObserver(subjectAreaObserver) }
        subjectAreaObserver = nil
    }

    /// Tap to focus: focus and meter once on this sensor point (point-of-interest space), then hold
    /// until the scene changes, when the camera goes back to continuous focus and exposure.
    /// `lock` (AE/AF lock, as in the Camera app): hold focus and exposure even when the scene
    /// changes, until the next tap. Exposure compensation still moves a locked exposure.
    func focus(at point: CGPoint, lock: Bool = false) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
            device.focusPointOfInterest = point
            device.focusMode = .autoFocus
        }
        // Manual exposure stays as set: a tap only focuses.
        if manual == nil, device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
            device.exposurePointOfInterest = point
            device.exposureMode = .autoExpose
        }
        device.isSubjectAreaChangeMonitoringEnabled = !lock
        if lock {
            if let subjectAreaObserver { NotificationCenter.default.removeObserver(subjectAreaObserver) }
            subjectAreaObserver = nil
        } else {
            watchSubjectArea(of: device)
        }
    }

    /// Back to continuous focus and exposure across the whole frame.
    func resetFocus() {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let centre = CGPoint(x: 0.5, y: 0.5)
        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = centre }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = centre }
        if manual == nil, device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        device.isSubjectAreaChangeMonitoringEnabled = false
    }

    private var subjectAreaObserver: (any NSObjectProtocol)?

    private func watchSubjectArea(of device: AVCaptureDevice) {
        if let subjectAreaObserver { NotificationCenter.default.removeObserver(subjectAreaObserver) }
        subjectAreaObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: device, queue: nil
        ) { [weak self] _ in
            Task { await self?.resetFocus() }
        }
    }

    func exposureReadout() -> ExposureReadout? {
        guard let device else { return nil }
        let format = device.activeFormat
        return ExposureReadout(iso: device.iso, seconds: device.exposureDuration.seconds, bias: device.exposureTargetBias,
                               offset: device.exposureTargetOffset,
                               isoRange: format.minISO...max(format.minISO, format.maxISO),
                               secondsRange: format.minExposureDuration.seconds...max(format.minExposureDuration.seconds,
                                                                                       format.maxExposureDuration.seconds))
    }

    private func refreshRawFormats() {
        let formats = photoOutput.availableRawPhotoPixelFormatTypes
        rawFormats = [:]
        rawFormats[.proRAW] = formats.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat)
        rawFormats[.bayer] = formats.first(where: AVCapturePhotoOutput.isBayerRAWPixelFormat)
    }

    private func info(for device: AVCaptureDevice, lens: Lens) -> CameraInfo {
        let lenses = Lens.allCases.filter { AVCaptureDevice.default($0.deviceType, for: .video, position: .back) != nil }
        return CameraInfo(
            deviceID: device.uniqueID,
            lens: lens,
            lenses: lenses,
            activeColorSpace: device.activeColorSpace,
            supportedColorSpaces: device.activeFormat.supportedColorSpaces,
            availableKinds: RawKind.allCases.filter { rawFormats[$0] != nil },
            maxDimensions: photoOutput.maxPhotoDimensions
        )
    }

    /// Captures one RAW frame with the chosen pipeline and returns its DNG bytes.
    /// - Parameter rotationAngle: from the rotation coordinator's capture angle.
    func captureRAW(_ kind: RawKind, rotationAngle: CGFloat) async throws -> RawCapture {
        guard !rawFormats.isEmpty else { throw CameraError.noRaw }
        guard let format = rawFormats[kind] else { throw CameraError.unavailable(kind) }

        let settings = AVCapturePhotoSettings(rawPixelFormatType: format)
        if photoOutput.supportedFlashModes.contains(flash.mode) { settings.flashMode = flash.mode }
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        switch kind {
        case .bayer:
            // Required by AVFoundation for Bayer RAW (it throws otherwise).
            // Bayer RAW also needs zoom 1.0; this app never zooms the device.
            settings.photoQualityPrioritization = .speed
        case .proRAW:
            settings.photoQualityPrioritization = .quality
        }

        if let connection = photoOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(rotationAngle) {
            connection.videoRotationAngle = rotationAngle
        }

        let id = settings.uniqueID
        defer { inFlight[id] = nil }
        let (data, dimensions) = try await withCheckedThrowingContinuation { continuation in
            let delegate = RawCaptureDelegate(continuation: continuation)
            inFlight[id] = delegate  // the output holds its delegate weakly
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
        return RawCapture(data: data, kind: kind, dimensions: dimensions)
    }
}

/// Collects the RAW photo and resumes once the whole capture has finished.
private final class RawCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let continuation: CheckedContinuation<(Data, CMVideoDimensions), Error>
    private let wantRaw: Bool
    private var data: Data?
    private var error: Error?

    init(continuation: CheckedContinuation<(Data, CMVideoDimensions), Error>, wantRaw: Bool = true) {
        self.continuation = continuation
        self.wantRaw = wantRaw
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { self.error = error; return }
        if photo.isRawPhoto == wantRaw { data = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error = error ?? self.error {
            continuation.resume(throwing: error)
        } else if let data {
            continuation.resume(returning: (data, wantRaw ? resolvedSettings.rawPhotoDimensions : resolvedSettings.photoDimensions))
        } else {
            continuation.resume(throwing: CameraError.noData)
        }
    }
}
