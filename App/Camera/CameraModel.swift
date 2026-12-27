import AVFoundation
import ImageIO
import Observation
import QuartzCore
import UIKit

/// UI state for the camera screen.
@MainActor @Observable
final class CameraModel {
    enum Status { case starting, running, failed(String) }

    let service = CameraService()
    /// nil only if Metal is unavailable.
    let renderer = LivePreviewRenderer(colorPixelFormat: .bgra8Unorm)
    private(set) var status: Status = .starting
    private(set) var info: CameraInfo?
    private var frames = FrameProgress()
    var lastShot: URL? { frames.latest }
    private(set) var lastCapture: (kind: RawKind, dimensions: CMVideoDimensions)?
    private(set) var shotCount = RollStore.count()
    private var shutter = ShutterState()
    var isCapturing: Bool { shutter.capturing }
    private var timerTask: Task<Void, Never>?
    private var cameraVisible = false
    private var sessionReady = false
    private var committedLooks: [String: FilmLook] = [:]
    private(set) var accessDenied = false
    var pendingFrames: Set<String> { frames.pending }
    private(set) var filmRequests = FilmRequests()

    /// Full film render of each shot, saved as a JPEG beside its DNG.
    let developer: FilmDeveloper?
    /// Bumped whenever a shot is developed, so the roll refreshes its thumbnails.
    private(set) var rollVersion = 0
    private(set) var lastDevelop: DevelopResult?

    /// spektrafilm's center-weighted meter before the film, instead of the camera's exposure.
    var autoExposure: Bool = UserDefaults.standard.object(forKey: "autoExposure") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoExposure, forKey: "autoExposure") }
    }

    // MARK: Camera Settings Sheet Preferences

    enum GrainPreset: String, CaseIterable {
        case subtle = "Subtle"
        case natural = "Natural"
        case heavy = "Heavy"

        var multiplier: Double {
            switch self {
            case .subtle: 0.65
            case .natural: 1.0
            case .heavy: 1.45
            }
        }
    }

    var showGrid: Bool = UserDefaults.standard.object(forKey: "showThirds") as? Bool ?? false {
        didSet { UserDefaults.standard.set(showGrid, forKey: "showThirds") }
    }
    var showLevel: Bool = UserDefaults.standard.object(forKey: "showLevel") as? Bool ?? false {
        didSet { UserDefaults.standard.set(showLevel, forKey: "showLevel") }
    }
    var shutterHaptics: Bool = UserDefaults.standard.object(forKey: "shutterHaptics") as? Bool ?? true {
        didSet { UserDefaults.standard.set(shutterHaptics, forKey: "shutterHaptics") }
    }
    var volumeShutter: Bool = UserDefaults.standard.object(forKey: "volumeShutter") as? Bool ?? true {
        didSet { UserDefaults.standard.set(volumeShutter, forKey: "volumeShutter") }
    }
    var grainPreset: GrainPreset = GrainPreset(rawValue: UserDefaults.standard.string(forKey: "grainPreset") ?? "") ?? .natural {
        didSet { UserDefaults.standard.set(grainPreset.rawValue, forKey: "grainPreset") }
    }

    /// Manually starred frames (persisted across Roll and Library Favorites).
    private(set) var starredIDs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "starredShots") ?? []) {
        didSet { UserDefaults.standard.set(Array(starredIDs), forKey: "starredShots") }
    }

    func toggleStar(_ shotID: String) {
        if starredIDs.contains(shotID) { starredIDs.remove(shotID) } else { starredIDs.insert(shotID) }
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
    private(set) var stockIndex: Int = UserDefaults.standard.integer(forKey: "stockIndex") {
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
    /// The viewfinder's preview angle on the display it's on, and the camera's angle for an
    /// upright phone (port down). With the capture angle, they map gravity onto the display (level).
    var previewRotationAngle: CGFloat = 90
    var portraitRotationAngle: CGFloat = 90

    // MARK: Camera controls (Emulsion camera screen)

    var flash = FlashSetting.off {
        didSet { Task { await service.setFlash(flash) } }
    }
    /// Exposure compensation in stops, applied to the camera's auto-exposure.
    var exposureBias: Float = 0 {
        didSet { Task { [bias = exposureBias] in await service.setExposureBias(bias) } }
    }
    private(set) var readout: ExposureReadout?

    /// Manual ISO and shutter speed (the side menu's AUTO / MANUAL), nil = auto-exposure.
    /// Saved, so the camera comes back the way it was left.
    var manual: ManualExposure? = UserDefaults.standard.data(forKey: "manualExposure")
        .flatMap { try? JSONDecoder().decode(ManualExposure.self, from: $0) } {
        didSet {
            UserDefaults.standard.set(manual.flatMap { try? JSONEncoder().encode($0) }, forKey: "manualExposure")
            Task { [manual] in await service.setManualExposure(manual) }
        }
    }
    var isManual: Bool { manual != nil }

    /// Manual from what the camera is exposing now, rounded to the nearest third stops, so
    /// switching over doesn't change the picture; or back to auto.
    func setManual(_ on: Bool) {
        guard on != isManual else { return }
        guard on else { manual = nil; return }
        let r = readout
        manual = ManualExposure(iso: Float(ExposureStops.nearest(ExposureStops.iso(in: r?.isoRange), to: Double(r?.iso ?? 100))),
                                seconds: ExposureStops.nearest(ExposureStops.shutter(in: r?.secondsRange), to: r?.seconds ?? 1.0 / 125))
        isLocked = false
    }

    /// Bias and manual exposure on the camera now in use (a lens change or flip starts afresh).
    private func applyExposure() async {
        await service.setExposureBias(exposureBias)
        await service.setManualExposure(manual)
    }

    /// The lock button: AE/AF lock where they are, or back to continuous.
    func toggleLock() {
        isLocked.toggle()
        Task { [locked = isLocked] in
            if locked { await service.lockFocusAndExposure() } else { await service.resetFocus() }
        }
    }

    /// The picture's shape (the side menu's 4:3). The viewfinder shows it and each shot is
    /// saved with that crop, which Develop can change later. Waist-level is always square.
    var aspect: CaptureAspect = CaptureAspect(rawValue: UserDefaults.standard.string(forKey: "aspect") ?? "") ?? .fourThree {
        didSet {
            UserDefaults.standard.set(aspect.rawValue, forKey: "aspect")
            updateViewfinderStyle()
        }
    }
    var effectiveAspect: CaptureAspect { waistLevel ? .square : aspect }

    func cycleAspect() {
        let all = CaptureAspect.allCases
        aspect = all[(all.firstIndex(of: aspect)! + 1) % all.count]
    }

    func cycleFlash() {
        let all = FlashSetting.allCases
        flash = all[(all.firstIndex(of: flash)! + 1) % all.count]
    }

    func setLens(_ lens: Lens) async {
        guard lens != info?.lens, !isCapturing, !isFlipping else { return }
        isFlipping = true
        defer { isFlipping = false }
        isLocked = false
        do {
            let info = try await service.switchLens(to: lens)
            self.info = info
            if !info.availableKinds.contains(rawKind), let first = info.availableKinds.first { rawKind = first }
            await applyExposure()
            updateViewfinderStyle()
            sessionReady = true
            status = .running
        } catch {
            trace(error.localizedDescription)
            status = .failed("Camera unavailable. Try switching cameras.")
        }
    }

    /// ISO / shutter speed for the readout, a few times a second while the camera runs.
    func pollExposure() async {
        while !Task.isCancelled {
            readout = await service.exposureReadout()
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    // MARK: Rolls ("PORTRA 400 · 12 / 36")

    private(set) var rolls: [FilmRoll] = RollBook.all()
    var currentRoll: FilmRoll? { stock.flatMap { s in rolls.last { $0.stock == s.id && !$0.isFinished } } }
    /// The frame the next shot will be, and the roll's length.
    var frameCounter: (next: Int, capacity: Int) { (currentRoll?.nextFrame ?? 1, currentRoll?.capacity ?? 36) }

    // MARK: iPhone Duo (M7)

    /// nil on phones without a hinge.
    private(set) var hingeStatus: UIHinge.Status?
    private(set) var hingeAngle: CGFloat = 0
    /// Half-folded: the waist-level finder (square 6×6 frame, square photos).
    var waistLevel: Bool { hingeStatus == .partiallyOpen }
    /// The rear camera points at the person holding the phone (Duo flipped open): mirror the viewfinder.
    private(set) var rearFacesUser = false
    /// Show the live film viewfinder to the subject on the outer display (CameraCaptureAccessory).
    /// Off unless asked for: it keeps the outer display lit, which costs battery and heat.
    var subjectView = UserDefaults.standard.bool(forKey: "subjectView") {
        didSet { UserDefaults.standard.set(subjectView, forKey: "subjectView") }
    }
    private(set) var subjectViewAvailable = false
    /// Self-timer in seconds (0 = off) and the running countdown.
    var selfTimer = 0
    var countdown: Int? { shutter.remaining }

    func hingeChanged(_ status: UIHinge.Status?, angle: CGFloat) {
        hingeStatus = status
        hingeAngle = angle
        updateViewfinderStyle()
    }

    /// Front cameras facing the person right now, best first (direction coordinator).
    private(set) var selfieCameras: [String] = []
    /// A short note on the viewfinder after a flip: which camera is live.
    private(set) var cameraNote: String?

    /// Opening or closing iPhone Duo turns a different front camera to the person: follow it.
    func selfieCamerasChanged(_ ids: [String]) {
        guard ids != selfieCameras else { return }
        selfieCameras = ids
        // The virtual front camera follows the fold itself; only a physical one needs swapping.
        if isFront, info?.followsFold == false, let id = info?.deviceID, !ids.isEmpty, !ids.contains(id) {
            trace("selfie camera changed: following")
            Task { await switchFront() }
        }
    }

    func rearFacesUserChanged(_ facing: Bool) {
        rearFacesUser = facing
        updateViewfinderStyle()
    }

    func subjectViewAvailabilityChanged(_ available: Bool) { subjectViewAvailable = available }


    private func updateViewfinderStyle() {
        renderer?.setStyle(ViewfinderStyle(fill: effectiveAspect != .fourThree, mirrored: isFront || rearFacesUser))
    }

    func setCameraVisible(_ visible: Bool) {
        cameraVisible = visible
        if visible && accessDenied && AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
            accessDenied = false
            status = .starting
            Task { await start() }
        }
        if !visible {
            isComparing = false
            handleCancellation(shutter.cancel())
        }
    }

    func shutterPressed() async {
        await perform(shutter.press(delay: selfTimer, ready: canShoot))
    }

    private func handleCancellation(_ action: ShutterState.Action) {
        if action == .cancel {
            timerTask?.cancel()
            timerTask = nil
            UIAccessibility.post(notification: .announcement, argument: "Timer canceled")
        }
    }

    private func perform(_ action: ShutterState.Action) async {
        switch action {
        case .start(let token):
            if countdown == selfTimer {
                UIAccessibility.post(notification: .announcement, argument: "Timer started. Press shutter to cancel")
            }
            timerTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let next = self.shutter.tick(token, ready: self.canShoot)
                await self.perform(next)
            }
        case .cancel: handleCancellation(action)
        case .capture:
            timerTask = nil
            await shoot()
        case .unavailable:
            timerTask = nil
            showNote("Camera unavailable. Try again.")
        case .none: break
        }
    }

    /// Tap to focus: a touch on the viewfinder, in its own points. Returns false for a touch
    /// outside the picture (nothing to focus on).
    @discardableResult
    func focus(atViewPoint point: CGPoint, viewSize: CGSize, lock: Bool = false) -> Bool {
        guard let sensor = renderer?.sensorPoint(forViewPoint: point, viewSize: viewSize) else { return false }
        isLocked = lock
        Task { await service.focus(at: sensor, lock: lock) }
        return true
    }

    /// AE/AF lock is on (touch and hold on the viewfinder); the next tap, or a lens change, ends it.
    private(set) var isLocked = false

    /// Pinch on the viewfinder: in past the main lens goes to the ultra wide, out comes back.
    func pinchLens(zoomingIn: Bool) async {
        guard !isFront, let info, info.lenses.count > 1 else { return }
        let target: Lens = zoomingIn ? .wide : .ultraWide
        guard target != info.lens, info.lenses.contains(target) else { return }
        await setLens(target)
    }

    /// Bumped as each picture is taken: the viewfinder blinks, as in the Camera app.
    private(set) var shutterBlinks = 0

    var availableKinds: [RawKind] { info?.availableKinds ?? [] }
    var canShoot: Bool {
        guard cameraVisible, sessionReady, !isFlipping, !isCapturing, filmRequests.pending == nil, let stock, luts[stock] != nil else { return false }
        return isFront || availableKinds.contains(rawKind)
    }
    var isFront: Bool { info?.isFront ?? false }

    /// Flip between the rear camera (RAW) and the front camera (processed HEIF, mirrored preview).
    private(set) var isFlipping = false

    func flipCamera() async {
        trace("flip tapped (\(isFront ? "front" : "rear"))")
        // A tap that can't act says why, rather than looking like a dead button.
        if isFlipping { showNote("Still switching camera…"); trace("tap ignored: still switching"); return }
        // A shot still being read out fails if the camera changes under it: wait for it (SpektraCam does too).
        if isCapturing {
            showNote("Saving the last picture…")
            trace("waiting for the shot")
            for _ in 0..<100 where isCapturing { try? await Task.sleep(for: .milliseconds(100)) }
            if isCapturing { trace("tap dropped: still capturing"); return }
        }
        if isFront { await switchFront(toRear: true) } else { await switchFront() }
    }

    /// Camera diagnostics available from the Debug menu.
    private(set) var switchLog: [String] = []
    private func trace(_ line: String) {
        let t = Date.now.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
        switchLog = Array((switchLog + ["\(t) \(line)"]).suffix(8))
    }

    /// To the front camera facing the person (or back to the rear camera), then checks it is
    /// really delivering pictures and says which camera is live.
    private func switchFront(toRear: Bool = false) async {
        guard !isFlipping else { return }
        isFlipping = true
        isLocked = false
        defer { isFlipping = false }
        let before = renderer?.snapshot()?.serial ?? 0
        trace("\(toRear ? "to rear" : "to front") from \(info?.deviceID.suffix(12) ?? "-"), facing \(selfieCameras.map { String($0.suffix(12)) })")
        await service.watchRuntimeErrors()
        await service.clearRuntimeError()
        do {
            let info = try await service.switchLens(to: .wide, front: !toRear, preferredFrontIDs: selfieCameras)
            self.info = info
            // Back on the rear camera: a RAW kind it has, or the shutter stays off.
            if toRear, !info.availableKinds.contains(rawKind), let first = info.availableKinds.first { rawKind = first }
            await applyExposure()
            updateViewfinderStyle()
            let name = await service.currentCameraName
            trace("now \(await service.diagnostics), RAW \(info.availableKinds.map(\.rawValue))")
            showNote(toRear ? "Main camera" : "Selfie · \(name)")
            // A session that stops after the switch would leave the last frame on screen,
            // looking as if nothing happened.
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                if (renderer?.snapshot()?.serial ?? 0) > before + 2 { sessionReady = true; status = .running; return }
            }
            let error = await service.runtimeError
            let running = await service.isRunning
            sessionReady = false
            trace("no frames from \(name)")
            trace("Running \(running), error \(error ?? "none")")
            status = .failed("No picture. Try switching cameras.")
        } catch {
            trace("failed: \(error.localizedDescription)")
            trace(error.localizedDescription)
            status = .failed("Camera unavailable. Try switching cameras.")
            showNote("Couldn't switch camera")
        }
    }

    private var noteTask: Task<Void, Never>?
    private func showNote(_ text: String) {
        cameraNote = text
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { cameraNote = nil }
        }
    }

    /// Seconds from launch to each startup step, shown in the debug overlay.
    struct StartupTimes { var camera: Double?; var luts: Double? }
    private(set) var startup = StartupTimes()
    let launchTime = CACurrentMediaTime()

    func start() async {
        do {
            guard let renderer else { throw CameraError.cannotAdd }
            guard catalogue != nil else { throw CubeLUTError.missing("Stocks/catalogue.json") }
            #if DEBUG && targetEnvironment(simulator)
            if UserDefaults.standard.bool(forKey: "EmulsionFixture") {
                let url = URL.documentsDirectory.appending(path: "hybrid-test.png")
                if FileManager.default.fileExists(atPath: url.path) {
                    luts = await luts.adding(bag, device: renderer.device, bake: bakeClosure)
                    applyStock()
                    status = .running
                    await renderer.previewFixture(url)
                    return
                }
            }
            #endif
            let initialBag = bag
            async let lutLoad = luts.adding(initialBag, device: renderer.device, bake: bakeClosure)
            let info = try await service.start(frameDelegate: renderer)
            startup.camera = CACurrentMediaTime() - launchTime
            self.info = info
            await applyExposure()
            updateViewfinderStyle()
            // Fall back if the remembered pipeline isn't on this device (e.g. no ProRAW).
            if !info.availableKinds.contains(rawKind), let first = info.availableKinds.first {
                rawKind = first
            }
            let initial = await lutLoad
            for film in initialBag where bagIDs.contains(film.id) && luts[film] == nil {
                luts.install(film, from: initial)
            }
            applyStock()
            sessionReady = true
            startup.luts = CACurrentMediaTime() - launchTime
            status = info.availableKinds.isEmpty ? .failed(CameraError.noRaw.localizedDescription) : .running
            if let stock, luts[stock] == nil, filmRequests.pending == nil { load(stock) }
            Task(priority: .utility) { await FilmDeveloper.prepareRAW9Resources() }
        } catch {
            trace(error.localizedDescription)
            if case CameraError.accessDenied = error {
                accessDenied = true
                status = .failed("Camera access is off")
            } else if case CameraError.noCamera = error {
                status = .failed("No rear camera. Import a photo in Library to edit it.")
            } else {
                status = .failed("Camera unavailable. Reopen Emulsion to try again.")
            }
        }
    }

    func selectStock(offset: Int) {
        guard !bag.isEmpty else { return }
        load(bag[(stockIndex + offset + bag.count) % bag.count])
    }

    func load(_ stock: Stock) {
        request(FilmChoice(ids: bagIDs, active: stockIndex, target: stock.id,
                           replacing: bagIDs.contains(stock.id) ? nil : self.stock?.id))
    }

    func cancelFilmRequest() { _ = filmRequests.begin(nil) }

    func retryFilm() {
        if let failed = filmRequests.failed { request(failed) }
    }

    private func request(_ choice: FilmChoice) {
        guard choice.ids == bagIDs, choice.active == stockIndex,
              let next = choice.result, let target = catalogue?.stock(choice.target), let renderer else { return }
        let token = filmRequests.begin(choice)
        func commit(_ prepared: LUTLibrary) {
            guard filmRequests.finish(token, success: prepared[target] != nil) != nil else { return }
            luts.install(target, from: prepared)
            luts = luts.keeping(Set(next.ids))
            bagIDs = next.ids
            stockIndex = next.active
        }
        if luts[target] != nil {
            let cached = luts
            commit(cached)
            return
        }
        Task {
            let prepared = await luts.adding([target], device: renderer.device, bake: bakeClosure)
            commit(prepared)
        }
    }

    // MARK: Film suggestions (Apple Intelligence)

    /// Films suggested for what the camera sees, best first; empty when none were asked for.
    private(set) var suggestions: [FilmIntelligence.Suggestion] = []
    private(set) var isSuggesting = false
    private(set) var suggestionError: String?

    /// Looks at the current viewfinder frame and suggests three films for it.
    func suggestFilms() async {
        guard !isSuggesting, let catalogue, let frame = renderer?.snapshot() else { return }
        isSuggesting = true
        suggestionError = nil
        defer { isSuggesting = false }
        let picture = await Task.detached(priority: .userInitiated) { frame.cgImage().map(SendablePicture.init) }.value
        guard let picture else { return }
        do {
            suggestions = try await FilmIntelligence.suggestFilms(for: picture.image, orientation: picture.orientation,
                                                                  catalogue: catalogue)
        } catch {
            suggestionError = "Try film suggestions again when the camera is ready."
        }
    }

    func clearSuggestions() { suggestions = []; suggestionError = nil }

    /// Shelf long-press: put a film in the bag in place of one of its rolls.
    func addToBag(_ stock: Stock, replacing id: String) {
        request(FilmChoice(ids: bagIDs, active: stockIndex, target: stock.id, replacing: id))
    }

    /// Spectral stocks get their viewfinder LUT baked on the device with the film's default look.
    private var bakeClosure: @Sendable (Stock) async -> SendableTexture? {
        { [developer] stock in
            try? await developer?.bakeViewfinderLUT(for: stock, look: FilmLookDefaults.look(for: stock.id))
        }
    }

    /// From Develop: make a look the film's default (new captures, and a re-baked viewfinder LUT).
    func setDefaultLook(_ look: FilmLook, for stock: Stock) {
        if committedLooks[stock.id] == nil { committedLooks[stock.id] = FilmLookDefaults.look(for: stock.id) }
        FilmLookDefaults.set(look, for: stock.id)
        guard let renderer else { return }
        Task {
            let prepared = await luts.removing(stock.id).adding([stock], device: renderer.device, bake: bakeClosure)
            guard FilmLookDefaults.look(for: stock.id) == look, prepared[stock] != nil else { return }
            committedLooks[stock.id] = look
            if bagIDs.contains(stock.id) {
                luts.install(stock, from: prepared)
                if self.stock?.id == stock.id { applyStock() }
            }
        }
    }

    private func applyStock() {
        guard let stock else { renderer?.setFilm(lut: nil, input: .displayP3); return }
        renderer?.setFilm(lut: luts[stock], input: stock.lutInput)
    }

    private func shoot() async {
        defer { shutter.finish() }
        guard let stock else { return }
        var original: URL?
        shutterBlinks += 1
        let angle = captureRotationAngle
        let shape = effectiveAspect
        let square = waistLevel
        let look = committedLooks[stock.id] ?? FilmLookDefaults.look(for: stock.id)
        let useMeter = !isFront && !isManual && autoExposure
        let timestamp = Date.now
        do {
            let shotStock = stock  // the roll loaded when the shutter fired
            let front = isFront
            let capture = front
                ? try await service.captureProcessed(rotationAngle: angle)
                : try await service.captureRAW(rawKind, rotationAngle: angle)
            let url = try RollStore.saveDNG(capture.data, tag: front ? "FRONT" : capture.kind.fileTag,
                                            fileExtension: front ? "heic" : "dng")
            original = url
            var recipe = Recipe(film: shotStock.id, paper: shotStock.paper, scanFilm: shotStock.scanFilm,
                                rawKind: front ? "HEIF" : capture.kind.rawValue,
                                // Manual exposure is the photographer's: the Lab meter leaves it alone.
                                autoExposure: useMeter, capturedAt: timestamp)
            recipe.look = look
            if abs(recipe.look.grain - 1.0) < 0.001, grainPreset != .natural {
                recipe.look.grain = grainPreset.multiplier
            }
            if square { recipe.crop = "square" }
            if shape != .fourThree {
                let portrait = Int(angle.rounded()).isMultiple(of: 180) == false
                recipe.edit.crop = shape.centredCrop(portrait: portrait)
                recipe.edit.cropAspect = portrait ? 1 / shape.ratio : shape.ratio
            }
            let placed = RollBook.record(shot: url.deletingPathExtension().lastPathComponent, stock: shotStock.id)
            recipe.roll = placed.roll.id
            recipe.frame = placed.frame
            rolls = RollBook.all()
            try RollStore.saveRecipe(recipe, besideDNG: url)
            frames.captured(url)
            lastCapture = (capture.kind, capture.dimensions)
            shotCount += 1
            status = .running
            develop(url, stock: shotStock, settings: recipe.settings(grainSeed: .random(in: .min ... .max)))
            rollVersion += 1
        } catch {
            trace(error.localizedDescription)
            if let original {
                frames.captured(original)
                shotCount += 1
                rollVersion += 1
                status = .failed("Original saved. Open Roll to finish editing.")
            } else {
                status = .failed("Photo not saved. Check storage and try again.")
            }
        }
    }

    func editSaved(_ shot: Shot) {
        if frames.publish(shot.jpeg, for: shot.dng) {
            if sessionReady { status = .running }
        }
        rollVersion += 1
    }

    // MARK: Library (imported photos)

    /// Gives an imported original a recipe (the loaded film, the photo's own exposure) and
    /// develops it in the background.
    func registerImport(_ url: URL) {
        let film = stock ?? catalogue?.stock(catalogue?.defaultBag.first ?? "")
        guard let film else { return }
        let shot = Shot(dng: url)
        let isRaw: Bool = if case .raw = shot.source { true } else { false }
        var recipe = Recipe(film: film.id, paper: film.paper, scanFilm: film.scanFilm,
                            rawKind: isRaw ? "RAW" : "Import", autoExposure: false,
                            capturedAt: LibraryStore.captureDate(of: url))
        recipe.look = FilmLookDefaults.look(for: film.id)
        if abs(recipe.look.grain - 1.0) < 0.001, grainPreset != .natural {
            recipe.look.grain = grainPreset.multiplier
        }
        do {
            try shot.save(recipe)
            develop(url, stock: film, settings: recipe.settings(grainSeed: .random(in: .min ... .max)))
        } catch {
            trace(error.localizedDescription)
        }
        rollVersion += 1
    }

    /// Renders in the background; the shutter stays free.
    private func develop(_ dng: URL, stock: Stock, settings: DevelopSettings) {
        let shot = Shot(dng: dng)
        guard let developer else {
            status = .failed("Original saved. Development unavailable.")
            return
        }
        frames.begin(shot.id)
        Task(priority: .utility) {
            defer { frames.finish(shot.id); rollVersion += 1 }
            do {
                let jpeg = dng.deletingPathExtension().appendingPathExtension("jpg")
                let result = try await developer.develop(shot.source, stock: stock, settings: settings)
                guard FileManager.default.fileExists(atPath: dng.path), !shot.isDeveloped else { return }
                try result.jpeg.write(to: jpeg, options: .atomic)
                if frames.publish(jpeg, for: dng) { lastDevelop = result }
            } catch {
                trace(error.localizedDescription)
                if lastShot == dng { status = .failed("Original saved. Open Roll to retry development.") }
            }
        }
    }
}


/// A CGImage and its orientation handed across actors.
struct SendablePicture: @unchecked Sendable {
    let image: CGImage
    let orientation: CGImagePropertyOrientation
    init(_ pair: (CGImage, CGImagePropertyOrientation)) { image = pair.0; orientation = pair.1 }
}

/// The picture's shape, long side to short (the camera's sensor is 4:3). The viewfinder and
/// the saved crop turn with the picture: 3:2 is 2:3 held upright.
enum CaptureAspect: String, CaseIterable, Sendable {
    case fourThree = "4:3", square = "1:1", threeTwo = "3:2", sixteenNine = "16:9"

    /// Long side ÷ short side.
    var ratio: Double {
        switch self { case .fourThree: 4 / 3; case .square: 1; case .threeTwo: 3 / 2; case .sixteenNine: 16 / 9 }
    }

    /// Width ÷ height of the viewfinder held upright (portrait).
    var portraitRatio: CGFloat { CGFloat(1 / ratio) }

    /// The largest centred frame of this shape in a 4:3 picture, normalised (0–1, top-left
    /// origin), as Develop's crop stores it. `portrait`: the picture is taller than wide.
    func centredCrop(portrait: Bool) -> CGRect {
        let sensor = 4.0 / 3
        // Along the long side and the short side, as fractions of the picture.
        let long = ratio >= sensor ? 1 : ratio / sensor
        let short = ratio >= sensor ? sensor / ratio : 1
        let w = portrait ? short : long, h = portrait ? long : short
        return CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }
}

/// The stops the manual dials offer, in thirds, as a film camera marks them.
enum ExposureStops {
    struct Stop: Hashable, Sendable {
        let value: Double
        let label: String
        /// A full stop: a longer tick with its label on the dial.
        let major: Bool
    }

    private static let isoThirds: [Double] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800,
                                             1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
    private static let isoFull: Set<Double> = [25, 50, 100, 200, 400, 800, 1600, 3200, 6400, 12800]

    /// ISO, low to high (up the dial is brighter).
    static func iso(in range: ClosedRange<Float>?) -> [Stop] {
        let r = range.map { Double($0.lowerBound) * 0.97...Double($0.upperBound) * 1.03 } ?? 25...3200
        return isoThirds.filter(r.contains).map { Stop(value: $0, label: "\(Int($0))", major: isoFull.contains($0)) }
    }

    private static let shutterDenominators: [Double] = [8000, 6400, 5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640,
                                                        500, 400, 320, 250, 200, 160, 125, 100, 80, 60, 50, 40, 30, 25,
                                                        20, 15, 13, 10, 8, 6, 5, 4, 3]
    private static let shutterFull: Set<Double> = [8000, 4000, 2000, 1000, 500, 250, 125, 60, 30, 15, 8, 4]
    private static let longSeconds: [(Double, Bool)] = [(0.4, false), (0.5, true), (0.6, false), (0.8, false), (1, true)]

    /// Shutter speeds, fast to slow (up the dial is brighter).
    static func shutter(in range: ClosedRange<Double>?) -> [Stop] {
        let r = range.map { $0.lowerBound * 0.97...$0.upperBound * 1.03 } ?? (1.0 / 8000)...(1.0 / 3)
        let fast = shutterDenominators.map { Stop(value: 1 / $0, label: "1/\(Int($0))", major: shutterFull.contains($0)) }
        let slow = longSeconds.map { Stop(value: $0.0, label: shutterLabel($0.0), major: $0.1) }
        return (fast + slow).filter { r.contains($0.value) }
    }

    /// Exposure compensation, −2 to +2 in tenths (as the viewfinder drag sets it).
    static let bias: [Stop] = (-20...20).map { i in
        let ev = Double(i) / 10
        return Stop(value: ev, label: i == 0 ? "0" : String(format: "%+.0f", ev), major: i % 10 == 0)
    }

    static func shutterLabel(_ seconds: Double) -> String {
        seconds >= 0.35 ? (seconds >= 1 ? String(format: "%.0f\"", seconds) : String(format: "%.1f\"", seconds))
                        : "1/\(Int((1 / max(seconds, 1e-4)).rounded()))"
    }

    /// The stop closest in exposure (ratios, not differences: 1/125 is nearer 1/100 than 1/250).
    static func nearest(_ stops: [Stop], to value: Double) -> Double {
        stops.min { abs(log2($0.value / value)) < abs(log2($1.value / value)) }?.value ?? value
    }

    static func index(_ stops: [Stop], of value: Double) -> Int {
        stops.indices.min { abs(log2(stops[$0].value / max(value, 1e-6))) < abs(log2(stops[$1].value / max(value, 1e-6))) } ?? 0
    }
}
