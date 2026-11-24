import AVFoundation
import Observation
import QuartzCore

/// UI state for the camera screen.
@MainActor @Observable
final class CameraModel {
    enum Status { case starting, running, failed(String) }

    let service = CameraService()
    /// nil only if Metal is unavailable.
    let renderer = LivePreviewRenderer(colorPixelFormat: .bgra8Unorm)
    private(set) var status: Status = .starting
    private(set) var info: CameraInfo?
    private(set) var lastShot: URL?
    private(set) var lastCapture: (kind: RawKind, dimensions: CMVideoDimensions)?
    private(set) var shotCount = RollStore.count()
    private(set) var isCapturing = false

    /// Full film render of each shot, saved as a JPEG beside its DNG (M4.1).
    private let developer: FilmDeveloper?
    private(set) var developing = 0
    private(set) var lastDevelop: DevelopResult?

    /// spektrafilm's center-weighted meter before the film, instead of the camera's exposure.
    var autoExposure: Bool = UserDefaults.standard.object(forKey: "autoExposure") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoExposure, forKey: "autoExposure") }
    }

    init() {
        if let renderer, let library = renderer.device.makeDefaultLibrary() {
            developer = try? FilmDeveloper(device: renderer.device, library: library)
        } else {
            developer = nil
        }
        if let catalogue {
            let saved = (UserDefaults.standard.stringArray(forKey: "bag") ?? []).filter { catalogue.stock($0) != nil }
            bagIDs = saved.isEmpty ? catalogue.defaultBag.filter { catalogue.stock($0) != nil } : saved
        }
        if !bagIDs.indices.contains(stockIndex) { stockIndex = 0 }
    }

    /// The RAW pipeline the shutter uses. Remembered between launches.
    var rawKind: RawKind = RawKind(rawValue: UserDefaults.standard.string(forKey: "rawKind") ?? "") ?? .proRAW {
        didSet { UserDefaults.standard.set(rawKind.rawValue, forKey: "rawKind") }
    }

    /// Every film on the shelf (Stocks/catalogue.json).
    let catalogue: FilmCatalogue? = try? FilmCatalogue.load()

    /// The five rolls in the bag and the one loaded in the camera (both remembered).
    private(set) var bagIDs: [String] = [] {
        didSet { UserDefaults.standard.set(bagIDs, forKey: "bag") }
    }
    var bag: [Stock] { bagIDs.compactMap { catalogue?.stock($0) } }
    private(set) var luts = LUTLibrary()
    var stockIndex: Int = UserDefaults.standard.integer(forKey: "stockIndex") {
        didSet {
            UserDefaults.standard.set(stockIndex, forKey: "stockIndex")
            applyStock()
        }
    }
    var stock: Stock? { bag.indices.contains(stockIndex) ? bag[stockIndex] : bag.first }

    /// Hold-to-compare: show the camera without the film look.
    var isComparing = false {
        didSet { renderer?.setBypass(isComparing) }
    }

    /// Updated by the preview's rotation coordinator.
    var captureRotationAngle: CGFloat = 90

    var availableKinds: [RawKind] { info?.availableKinds ?? [] }
    var canShoot: Bool { availableKinds.contains(rawKind) && !isCapturing }

    /// Seconds from launch to each startup step, shown in the debug overlay.
    struct StartupTimes { var camera: Double?; var luts: Double? }
    private(set) var startup = StartupTimes()
    let launchTime = CACurrentMediaTime()

    func start() async {
        do {
            guard let renderer else { throw CameraError.cannotAdd }
            guard catalogue != nil else { throw CubeLUTError.missing("Stocks/catalogue.json") }
            async let lutLoad = luts.adding(bag, device: renderer.device)
            let info = try await service.start(frameDelegate: renderer)
            startup.camera = CACurrentMediaTime() - launchTime
            self.info = info
            // Fall back if the remembered pipeline isn't on this device (e.g. no ProRAW).
            if !info.availableKinds.contains(rawKind), let first = info.availableKinds.first {
                rawKind = first
            }
            luts = await lutLoad
            startup.luts = CACurrentMediaTime() - launchTime
            applyStock()
            if let failure = luts.failures.values.first {
                status = .failed(failure)
                return
            }
            status = info.availableKinds.isEmpty ? .failed(CameraError.noRaw.localizedDescription) : .running
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func selectStock(offset: Int) {
        stockIndex = (stockIndex + offset + bag.count) % bag.count
    }

    /// From the shelf: select the stock if it's in the bag, else swap it in for the current roll.
    func load(_ stock: Stock) {
        if let index = bagIDs.firstIndex(of: stock.id) {
            stockIndex = index
            return
        }
        guard bagIDs.indices.contains(stockIndex), let renderer else { return }
        bagIDs[stockIndex] = stock.id
        applyStock()  // camera frames show unfiltered until the LUT is in, a fraction of a second
        Task {
            luts = await luts.adding([stock], device: renderer.device).keeping(Set(bagIDs))
            applyStock()
        }
    }

    private func applyStock() {
        guard let stock else { renderer?.setFilm(lut: nil, input: .displayP3); return }
        renderer?.setFilm(lut: luts[stock], input: stock.lutInput)
    }

    func shoot() async {
        guard canShoot, let stock else { return }
        isCapturing = true
        defer { isCapturing = false }
        do {
            let shotStock = stock  // the roll loaded when the shutter fired
            let capture = try await service.captureRAW(rawKind, rotationAngle: captureRotationAngle)
            let url = try RollStore.saveDNG(capture.data, tag: capture.kind.fileTag)
            let recipe = Recipe(film: shotStock.id, paper: shotStock.paper, scanFilm: shotStock.scanFilm,
                                rawKind: capture.kind.rawValue, autoExposure: autoExposure, capturedAt: .now)
            try RollStore.saveRecipe(recipe, besideDNG: url)
            lastShot = url
            lastCapture = (capture.kind, capture.dimensions)
            shotCount += 1
            status = .running
            develop(url, stock: shotStock, autoExposure: recipe.autoExposure)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Renders in the background; the shutter stays free.
    private func develop(_ dng: URL, stock: Stock, autoExposure: Bool) {
        guard let developer else { return }
        developing += 1
        Task(priority: .utility) {
            defer { developing -= 1 }
            do {
                let jpeg = dng.deletingPathExtension().appendingPathExtension("jpg")
                let result = try await developer.develop(rawAt: dng, stock: stock, autoExposure: autoExposure,
                                                         writingTo: jpeg)
                lastShot = jpeg
                lastDevelop = result
            } catch {
                status = .failed("Develop: \(error.localizedDescription)")
            }
        }
    }
}
