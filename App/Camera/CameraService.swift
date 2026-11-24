import AVFoundation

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
    case accessDenied, noCamera, cannotAdd, noRaw, unavailable(RawKind), noData

    var errorDescription: String? {
        switch self {
        case .accessDenied: "Camera access is off. Turn it on in Settings › Filmy."
        case .noCamera: "No rear camera found."
        case .cannotAdd: "Could not set up the camera."
        case .noRaw: "This camera can't capture RAW."
        case .unavailable(let kind): "\(kind.rawValue) isn't available on this camera."
        case .noData: "The camera returned no RAW data."
        }
    }
}

struct CameraInfo: Sendable {
    let deviceID: String
    /// Colour space of the viewfinder frames (P3 when wide colour is on).
    let activeColorSpace: AVCaptureColorSpace
    /// Colour spaces the active (photo) format offers. HLG here is a candidate for M3.
    let supportedColorSpaces: [AVCaptureColorSpace]
    /// RAW pipelines this camera supports, ProRAW first.
    let availableKinds: [RawKind]
    let maxDimensions: CMVideoDimensions
}

struct RawCapture: Sendable {
    let data: Data
    let kind: RawKind
    /// Size the camera actually delivered (may be smaller than requested).
    let dimensions: CMVideoDimensions
}

/// Owns the capture session. All AVFoundation configuration happens on this actor.
actor CameraService {
    /// Read by the preview layer on the main actor; only configured here.
    nonisolated(unsafe) let session = AVCaptureSession()

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "filmy.viewfinder", qos: .userInteractive)
    private var rawFormats: [RawKind: OSType] = [:]
    private var inFlight: [Int64: RawCaptureDelegate] = [:]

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
        session.commitConfiguration()

        let formats = photoOutput.availableRawPhotoPixelFormatTypes
        rawFormats[.proRAW] = formats.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat)
        rawFormats[.bayer] = formats.first(where: AVCapturePhotoOutput.isBayerRAWPixelFormat)

        session.startRunning()
        return CameraInfo(
            deviceID: device.uniqueID,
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
    private var data: Data?
    private var error: Error?

    init(continuation: CheckedContinuation<(Data, CMVideoDimensions), Error>) {
        self.continuation = continuation
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { self.error = error; return }
        if photo.isRawPhoto { data = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error = error ?? self.error {
            continuation.resume(throwing: error)
        } else if let data {
            continuation.resume(returning: (data, resolvedSettings.rawPhotoDimensions))
        } else {
            continuation.resume(throwing: CameraError.noData)
        }
    }
}
