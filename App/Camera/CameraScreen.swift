import AVFoundation
import AVKit
import SwiftUI

/// Keep one camera session mounted while browsing photos or choosing film.
struct RootView: View {
    @State private var model = CameraModel()
    /// `-EmulsionStartTab roll` (launch argument) opens on another tab: screenshots and UI checks.
    @State private var tab = EmTab(rawValue: UserDefaults.standard.string(forKey: "EmulsionStartTab")?.capitalized ?? "") ?? .camera
    @State private var shelfPreviews: ShelfPreviews?
    @State private var liveTiles: LiveTiles?
    @State private var hidesNavigation = false
    @State private var replacement: Stock?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func choose(_ stock: Stock) {
        if model.bagIDs.contains(stock.id) {
            model.load(stock)
            model.clearSuggestions()
            tab = .camera
        } else {
            replacement = stock
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            CameraScreen(model: model, liveTiles: liveTiles, tab: $tab, choose: choose)
                .environment(\.colorScheme, .dark)
                .modifier(FakeScreenSize())
                .accessibilityHidden(tab != .camera)
                .allowsHitTesting(tab == .camera)

            if tab != .camera {
                VStack(spacing: 0) {
                    if !hidesNavigation { CollectionHeader(selection: $tab) }
                    if tab == .shelf, let catalogue = model.catalogue, let previews = shelfPreviews {
                        ShelfView(catalogue: catalogue, bagIDs: model.bagIDs, current: model.stock?.id,
                                  previews: previews, live: liveTiles, embedded: true,
                                  onAddToBag: { model.addToBag($0, replacing: $1); tab = .camera },
                                  onChoose: choose)
                    } else if tab == .roll {
                        RollView(model: model, embedded: true, openCamera: { tab = .camera })
                    } else if tab == .library {
                        LibraryView(model: model)
                    }
                }
                .background(Color.black.ignoresSafeArea())
                .environment(\.colorScheme, .dark)
                .onPreferenceChange(HidesCollectionHeaderKey.self) { hidesNavigation = $0 }
                .transition(.opacity)
            }
        }
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .task {
            shelfPreviews = ShelfPreviews(renderer: model.renderer)
            liveTiles = LiveTiles(renderer: model.renderer)
            await model.start()
        }
        .task { await model.pollExposure() }
        .confirmationDialog("Load \(replacement?.name ?? "film")?",
                            isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } }),
                            titleVisibility: .visible, presenting: replacement) { film in
            if let current = model.stock {
                Button("Replace \(current.name) and load") { chooseReplacement(film, current) }
            }
            ForEach(model.bag.filter { $0.id != model.stock?.id }) { slot in
                Button("Replace \(slot.name) only") { chooseReplacement(film, slot) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Choose a slot. Only replacing the loaded film changes what you shoot next.")
        }
    }

    private func chooseReplacement(_ film: Stock, _ slot: Stock) {
        model.addToBag(film, replacing: slot.id)
        model.clearSuggestions()
        tab = .camera
    }
}

struct CameraScreen: View {
    @Bindable var model: CameraModel
    let liveTiles: LiveTiles?
    @Binding var tab: EmTab
    let choose: (Stock) -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var lastThumbnail: CGImage?
    @State private var showingDebug = false
    @State private var showingSettings = false
    @State private var filmsOpen = UserDefaults.standard.bool(forKey: "EmulsionShowFilms")
    /// Where the last tap-to-focus landed, in viewfinder points; its id restarts the reticle animation.
    @State private var focusTap: (point: CGPoint, id: Int)?
    /// The exposure when an up/down drag on the viewfinder began; nil when not dragging.
    @State private var exposureDragStart: Float?
    @State private var exposureTicks = 0
    @State private var lockFeedback = 0
    @State private var compareTask: Task<Void, Never>?
    /// Active camera occlusion regions (iPhone Duo's outer camera; the inner under-display camera
    /// while it streams), and where the viewfinder is, both in the screen's coordinate space.
    @State private var occlusions: [CGRect] = []
    @State private var viewfinderFrame: CGRect = .zero
    /// The dial open in place of the films (exposure, ISO or shutter), nil = films.
    /// `-EmulsionDial iso` (launch argument) starts with one open: screenshots and UI checks.
    @State private var dial = Dial(rawValue: UserDefaults.standard.string(forKey: "EmulsionDial") ?? "")
    /// Where each side column is (wide and book layouts), to keep its ends clear of a camera.
    @State private var columnFrames: [String: CGRect] = [:]

    enum Dial: String { case bias, iso, shutter }

    /// Only a strip wide enough for a column of controls counts (not a sliver of curved corner).
    /// `-EmulsionSideStrip 84` (launch argument) fakes the strip on other iPhones: screenshots and UI checks.
    nonisolated private static let space = "cameraScreen"

    /// Where the viewfinder's top and bottom rows must step aside for a camera. A camera at a
    /// corner moves that end of the row in (sideways), so the row stays at the edge of the
    /// picture; only a camera across most of the row moves it down (at most 64 pt).
    struct Clearance { var top = 0.0, topLeading = 0.0, topTrailing = 0.0, bottom = 0.0, bottomLeading = 0.0, bottomTrailing = 0.0 }

    private var chromeClearance: Clearance {
        let vf = viewfinderFrame
        var c = Clearance()
        guard vf.width > 0 else { return c }
        let band: CGFloat = 68
        func clear(_ rowBand: CGRect) -> (down: CGFloat, leading: CGFloat, trailing: CGFloat) {
            var down: CGFloat = 0, leading: CGFloat = 0, trailing: CGFloat = 0
            for region in occlusions {
                let hit = region.intersection(rowBand)
                guard !hit.isNull, hit.width > 1, hit.height > 1 else { continue }
                if hit.width > vf.width * 0.45 {
                    down = max(down, min(rowBand.minY == vf.minY ? hit.maxY - vf.minY : vf.maxY - hit.minY, 64))
                } else if hit.midX > vf.midX {
                    trailing = max(trailing, vf.maxX - hit.minX)
                } else {
                    leading = max(leading, hit.maxX - vf.minX)
                }
            }
            return (down, leading, trailing)
        }
        let top = clear(CGRect(x: vf.minX, y: vf.minY, width: vf.width, height: band))
        let bottom = clear(CGRect(x: vf.minX, y: vf.maxY - band, width: vf.width, height: band))
        c.top = top.down; c.topLeading = top.leading; c.topTrailing = top.trailing
        c.bottom = bottom.down; c.bottomLeading = bottom.leading; c.bottomTrailing = bottom.trailing
        return c
    }

    var body: some View {
        // Stay inside the system safe area so iPhone Duo's trailing vertical-bar region never clips
        // or swallows taps; every camera control lives in the safe main area and adapts around
        // active division (fold) and occlusion (camera) reserved regions.
        GeometryReader { geo in
            let main = geo.size
            let division = geo.reservedRegions(kind: .division).first(where: { $0.isActive && ($0.frame.width > 0 || $0.frame.height > 0) })?.frame
            let cameras = geo.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
            // On the inner display nothing may sit under the under-display camera while it's on:
            // the pages start below it. (One display: only the viewfinder's chrome moves.)
            let pagesTop = division == nil ? 0 : min(cameras.filter { $0.minY < 80 && $0.minX < main.width && $0.height < 120 }.map(\.maxY).max() ?? 0, 80)
            Group {
                if let d = division, d.width > d.height {
                    stackedPages(division: d, size: main)        // inner display, fold across: page 5
                } else if let d = division {
                    sideBySidePages(division: d, size: main)     // inner display, fold down the middle
                } else {
                    singleDisplay(size: main)                     // outer display, other iPhones, open flat: page 1
                }
            }
            .padding(.top, pagesTop)
            .frame(width: main.width, height: main.height)
            .coordinateSpace(.named(Self.space))
            .onChange(of: cameras, initial: true) { _, new in occlusions = new }
        }
        .background(Em.bg.ignoresSafeArea())
        .foregroundStyle(Em.ink)
        .onChange(of: phase == .active && tab == .camera, initial: true) { _, visible in
            if !visible { compareWhileHeld(false) }
            model.setCameraVisible(visible)
        }
        .onDisappear { compareWhileHeld(false); model.setCameraVisible(false) }
        .onChange(of: model.isManual) { _, _ in if !model.isManual || dial == .bias { dial = nil } }
        .background(HingeReader { model.hingeChanged($0, angle: $1) })
        .sensoryFeedback(.selection, trigger: model.stock?.id)
        // Camera Control (iPhone 16 and later) and the volume buttons: a full press takes the picture.
        .onCameraCaptureEvent(isEnabled: tab == .camera && model.volumeShutter) { event in
            if event.phase == .ended { Task { await model.shutterPressed() } }
        }
        .sheet(isPresented: $showingSettings) {
            CameraSettingsSheet(model: model, showingDebug: $showingDebug) { destination in
                tab = destination
            }
        }
        // The subject sees the film look on the outer display while you shoot on the inner one.
        // Only while the camera tab shows, and only when switched on: otherwise the outer display sleeps.
        .sceneAccessory {
            CameraCaptureAccessory(isEnabled: Binding(get: { model.subjectView && tab == .camera },
                                                      set: { if tab == .camera { model.subjectView = $0 } })) {
                if let renderer = model.renderer {
                    SubjectView(renderer: renderer, filmName: model.stock?.name ?? "", countdown: model.countdown)
                }
            }
            .onAvailabilityChange { model.subjectViewAvailabilityChanged($0) }
        }
        .task(id: "\(model.lastShot?.path ?? "")|\(model.rollVersion)") {
            if let newest = RollStore.shots().first {
                let loaded = await Thumbnails.load(newest.isDeveloped ? newest.jpeg : newest.dng, maxPixels: 160)
                if !Task.isCancelled { lastThumbnail = loaded }
            } else {
                lastThumbnail = nil
            }
        }
    }

    // MARK: Layouts

    @ViewBuilder private func singleDisplay(size: CGSize) -> some View {
        if size.width > size.height {
            wideLayout(size: size)
        } else {
            VStack(spacing: 0) {
                cameraBar
                viewfinder()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        VStack(spacing: 10) {
                            statusLine
                            suggestionPanel
                        }
                        .padding(.horizontal, 20)
                    }
                    .overlay(alignment: .bottom) {
                        if !model.isFront, let lenses = model.info?.lenses, lenses.count > 1 {
                            HStack(spacing: 0) {
                                ForEach(lenses, id: \.self) { lens in lensButton(lens, onPicture: true) }
                            }
                            .background(Em.scrim, in: .capsule)
                            .padding(.bottom, 8)
                        }
                    }
                // Share one fixed control area to preserve the viewfinder framing.
                Group {
                    if filmsOpen {
                        quickFilms.transition(.opacity)
                    } else {
                        VStack(spacing: 0) { shootingControls }
                    }
                }
                .frame(height: min(124, max(104, size.height * 0.15)))
                HStack {
                    rollButton.frame(width: 60)
                    Spacer()
                    shutter
                    Spacer()
                    flipButton(onPicture: false).frame(width: 60)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 22)
                .frame(height: 92)
                .background(Color.black)
            }
            .background(Color.black.ignoresSafeArea())
            .onChange(of: tab) { _, new in if new == .camera { filmsOpen = false } }
            .onChange(of: filmsOpen) { _, shown in if shown { dial = nil } }
        }
    }

    private var cameraBar: some View {
        HStack(spacing: 0) {
            flashButton(onPicture: false)
            Spacer()
            rawBadge
            Spacer()
            Button {
                model.setManual(!model.isManual)
                dial = model.isManual ? .iso : nil
                filmsOpen = false
            } label: {
                Text(model.isManual ? "M" : "A").font(.headline)
                    .foregroundStyle(model.isManual ? Em.amber : Em.ink)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(model.isManual ? "Manual exposure" : "Auto exposure")
            .accessibilityHint("Switch exposure mode")
            Spacer()
            settingsMenu()
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, min(64, max(0, occlusions.filter { $0.minY < 44 }.map(\.maxY).max() ?? 0)))
        .overlay(alignment: .topTrailing) {
            if model.selfTimer > 0 {
                Text("\(model.selfTimer)s").font(.caption2.bold()).foregroundStyle(Em.amber)
                    .padding(.trailing, 6).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var shootingControls: some View {
        if model.isManual || dial == .iso || dial == .shutter {
            HStack(spacing: 0) {
                Button("ISO \(isoText)") { openManualDial(.iso) }
                    .foregroundStyle(dial == .iso ? Em.amber : Em.ink).frame(minHeight: 44)
                Spacer()
                Text("M \(meterText)").foregroundStyle(Em.inkMuted)
                Spacer()
                Button(shutterValueText) { openManualDial(.shutter) }
                    .foregroundStyle(dial == .shutter ? Em.amber : Em.ink).frame(minWidth: 44, minHeight: 44)
                Spacer()
                Button { toggleFilms(true) } label: { Image(systemName: "film").frame(width: 44, height: 44) }
                    .accessibilityLabel("Choose film")
            }
            .font(.subheadline.monospacedDigit()).padding(.horizontal, 18)
            if let dial {
                self.dial(for: dial, axis: .horizontal).frame(height: 50).padding(.horizontal, 20)
            } else { filmSelector }
        } else {
            AdjustmentScale(value: Double(model.exposureBias), limit: 2, step: 0.1,
                            label: "Exposure compensation", readout: evText, fixed: true) {
                model.exposureBias = Float($0)
            }
            .padding(.horizontal, 20)
            filmSelector
        }
    }

    private func toggleFilms(_ open: Bool) {
        compareWhileHeld(false)
        withAnimation(.easeInOut(duration: 0.2)) { filmsOpen = open }
    }

    private var filmSelector: some View {
        HStack(spacing: 10) {
            Image(systemName: "film").foregroundStyle(Em.amber)
            Text(model.stock?.shortName ?? "Films").font(.body.weight(.medium)).lineLimit(1)
            Image(systemName: "chevron.up").font(.caption)
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .contentShape(.rect)
        .onTapGesture { toggleFilms(true) }
        .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
        .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { if $0.translation.height < -12 { toggleFilms(true) } })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Film, \(model.stock?.name ?? "none")")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggleFilms(true) }
        .accessibilityAction(named: "All films") { tab = .shelf }
        .accessibilityAction(named: model.isComparing ? "Restore film" : "Show unfiltered") { model.isComparing.toggle() }
    }

    // Keep the requested swatch centered while preparing it. Only mark the
    // committed stock as loaded. A failed or cancelled request recenters it.
    private var carouselID: String? {
        if let id = model.filmRequests.pending?.target, model.bagIDs.contains(id) { return id }
        return model.stock?.id
    }

    private func centerFilm(_ id: String?) {
        guard let id, id != carouselID, let film = model.bag.first(where: { $0.id == id }) else { return }
        if id == model.stock?.id, model.luts[film] != nil {
            model.cancelFilmRequest()
        } else {
            model.load(film)
        }
    }

    private var quickFilms: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { tab = .shelf } label: {
                    Image(systemName: "square.grid.2x2").frame(width: 60, height: 44)
                }
                .accessibilityLabel("All films")
                Button { toggleFilms(false) } label: {
                    HStack(spacing: 6) {
                        Text(model.stock?.shortName ?? "Films").font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                }
                .accessibilityHint("Close film strip")
                let position = model.bag.isEmpty ? 0 : model.stockIndex + 1
                Text(String(format: "%02d/%02d", position, model.bag.count))
                    .font(.system(.caption, design: .monospaced)).frame(width: 60)
                    .accessibilityLabel("Film \(position) of \(model.bag.count)")
            }
            GeometryReader { geo in
                let width = max(76, geo.size.width / 4)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 9) {
                            ForEach(model.bag) { film in
                                let active = film.id == model.stock?.id
                                Button {
                                    if active && carouselID == film.id { toggleFilms(false) }
                                    else { withAnimation(.snappy) { centerFilm(film.id) } }
                                } label: {
                                    swatch(film)
                                        .frame(width: width, height: max(44, geo.size.height - 10))
                                        .background(Em.surfaceRaised)
                                        .overlay(alignment: .bottomLeading) {
                                            LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .top, endPoint: .bottom)
                                            Text(film.shortName).font(.caption.bold()).lineLimit(1)
                                                .minimumScaleFactor(0.7).padding(5)
                                        }
                                        .clipShape(.rect(cornerRadius: 6))
                                        .overlay {
                                            if active {
                                                RoundedRectangle(cornerRadius: 9).stroke(Em.amber, lineWidth: 2).padding(-3)
                                            }
                                        }
                                }
                                .id(film.id)
                                .accessibilityLabel(film.name)
                                .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 5)
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, (geo.size.width - width) / 2, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned(anchor: .center))
                    .scrollPosition(id: Binding(get: { carouselID }, set: centerFilm), anchor: .center)
                    // The catalogue may arrive after the scroll view first lays out.
                    .onChange(of: model.bag.map(\.id), initial: true) { _, ids in
                        if let id = carouselID, ids.contains(id) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            if drag.translation.height > max(25, abs(drag.translation.width)) { toggleFilms(false) }
        })
        .accessibilityAction(.escape) { toggleFilms(false) }
    }

    /// Page 5: inner display folded across (waist-level when half-open). The top page is the
    /// wide layout's left half: the settings, the picture, the lenses. The crease is labelled; the
    /// bottom page has the films (or the dial) over roll · film · shutter · exposure. Nothing
    /// interactive on the fold.
    private func stackedPages(division d: CGRect, size: CGSize) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Em.space4) {
                settingsGroup(.vertical).frame(width: 88)
                Spacer(minLength: 0)
                viewfinder()
                    .overlay(alignment: .bottom) { statusOverlay }
                Spacer(minLength: 0)
                lensGroup(.vertical).frame(width: 52)
            }
            .padding(.horizontal, Em.space6)
            .padding(.vertical, Em.space2)
            .frame(height: d.minY)

            creaseLabel.frame(height: max(d.height, 28))

            VStack(spacing: Em.space4) {
                Spacer(minLength: 0)
                filmsOrDial(.horizontal, thickness: 72)
                    .frame(height: 72)
                shutterGroup(.horizontal, filmPill: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, Em.space6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.snappy(duration: 0.25), value: dial)
    }

    /// Inner display open like a book: the picture on the left page; the wide layout's four
    /// columns (settings, lenses, films or dial, shutter) on the right.
    private func sideBySidePages(division d: CGRect, size: CGSize) -> some View {
        let pad = Em.space4, gap = Em.space3
        let pageWidth = max(size.width - d.maxX, 0)
        let filmWidth = min(150, max(96, pageWidth - (88 + 52 + 96 + 3 * gap + 2 * pad)))
        return HStack(spacing: 0) {
            viewfinder()
                .overlay(alignment: .bottom) { statusOverlay }
                .padding(Em.space2)
                .frame(width: d.minX)

            Color.clear.frame(width: d.width)

            HStack(spacing: gap) {
                column("settings", width: 88) { settingsGroup(.vertical) }
                column("lens", width: 52) { lensGroup(.vertical) }
                column("films", width: filmWidth) { filmsOrDial(.vertical, thickness: filmWidth) }
                column("shutter", width: 96) { shutterGroup(.vertical) }
            }
            .padding(pad)
            .frame(width: pageWidth)
        }
        .animation(.snappy(duration: 0.25), value: dial)
    }

    /// The inner display open flat, wider than tall: settings down the left; the viewfinder at
    /// full height; then the lenses, the films (or the dial being set) and the shutter column.
    private func wideLayout(size: CGSize) -> some View {
        let pad = Em.space4
        let settingsWidth: CGFloat = 88, lensWidth: CGFloat = 52, shutterWidth: CGFloat = 96
        let filmWidth = min(150, max(108, size.width * 0.15))
        let height = size.height - 2 * pad
        let fixed = settingsWidth + lensWidth + filmWidth + shutterWidth + 4 * Em.space4 + 2 * pad
        let finderWidth = min(size.width - fixed, height * model.effectiveAspect.portraitRatio)
        return HStack(spacing: 0) {
            column("settings", width: settingsWidth) { settingsGroup(.vertical) }
            Spacer(minLength: Em.space4)
            viewfinder()
                .frame(width: finderWidth, height: finderWidth / model.effectiveAspect.portraitRatio)
                .overlay(alignment: .bottom) { statusOverlay }
            Spacer(minLength: Em.space4)
            HStack(spacing: Em.space4) {
                column("lens", width: lensWidth) { lensGroup(.vertical) }
                column("films", width: filmWidth) { filmsOrDial(.vertical, thickness: filmWidth) }
                column("shutter", width: shutterWidth) { shutterGroup(.vertical) }
            }
        }
        .padding(pad)
        .animation(.snappy(duration: 0.25), value: dial)
    }

    /// A side column of controls, its ends kept clear of a camera over them.
    private func column<C: View>(_ key: String, width: CGFloat, @ViewBuilder _ content: () -> C) -> some View {
        content()
            .columnClear(key, frames: columnFrames, occlusions: occlusions)
            .frame(width: width)
            .measured(key, into: $columnFrames)
    }

    /// Errors and suggestions, over the picture's lower edge (where the controls aren't on it).
    private var statusOverlay: some View {
        VStack(spacing: Em.space2) {
            statusLine
            suggestionPanel
        }
        .frame(maxWidth: 420)
        .padding(Em.space3)
    }

    // MARK: Pieces

    private func viewfinder() -> some View {
        ZStack {
            if let renderer = model.renderer {
                MetalViewfinder(
                    renderer: renderer,
                    deviceID: model.info?.deviceID,
                    isWideColor: model.info?.activeColorSpace != .sRGB,
                    isPaused: tab != .camera,
                    onCaptureAngle: { model.captureRotationAngle = $0 },
                    onPreviewAngle: { model.previewRotationAngle = $0 },
                    onPortraitAngle: { model.portraitRotationAngle = $0 },
                    onRearFacesUser: { model.rearFacesUserChanged($0) },
                    onSelfieCameras: { model.selfieCamerasChanged($0) }
                )
            }
            // Touches as in the Camera app (tap focus, hold AE/AF lock, drag exposure, swipe
            // rolls, pinch lenses). Under the chrome, so its buttons still take their taps.
            viewfinderTouches
                .accessibilityHidden(true)
            if let focusTap {
                FocusReticle(locked: model.isLocked, bias: model.exposureBias, dragging: exposureDragStart != nil) {
                    if !model.isLocked { self.focusTap = nil }
                }
                .id(focusTap.id)
                .position(focusTap.point)
            }
            // The shutter blink: the picture goes dark for a moment as each frame is taken.
            Color.black
                .keyframeAnimator(initialValue: 0.0, trigger: model.shutterBlinks) { view, opacity in
                    view.opacity(opacity)
                } keyframes: { _ in
                    LinearKeyframe(1, duration: 0.03)
                    LinearKeyframe(1, duration: 0.05)
                    LinearKeyframe(0, duration: 0.2)
                }
                .allowsHitTesting(false)
            if model.showGrid { DashedThirds() }
            if model.showLevel && !model.isFront && !model.rearFacesUser {
                LevelIndicator(captureAngle: model.captureRotationAngle, previewAngle: model.previewRotationAngle,
                               portraitAngle: model.portraitRotationAngle)
            }

            let clear = chromeClearance
            VStack(spacing: Em.space2) {
                if model.isLocked {
                    LockBanner().transition(.opacity)
                }
                Spacer()
                if model.rearFacesUser {
                    HStack { Spacer(); Text("Selfie").emEdge(Em.ink).padding(6).background(Em.scrim, in: .capsule) }
                }
            }
            .padding(.horizontal, Em.space4)
            .padding(.vertical, Em.space3)
            .padding(.top, clear.top)
            .padding(.bottom, clear.bottom)

            if let n = model.countdown {
                Text("\(n)").accessibilityLabel("Timer, \(n) seconds remaining").font(.system(size: 120, weight: .bold, design: .rounded)).shadow(radius: 10)
            }
            if model.isComparing {
                Text("No film").emEdge(Em.ink).padding(8).background(Em.scrim, in: .capsule)
            }
            if let note = model.cameraNote {
                Text(note).emEdge(Em.ink).padding(.horizontal, Em.space3).padding(.vertical, 8)
                    .background(Em.scrim, in: .capsule)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .aspectRatio(model.effectiveAspect.portraitRatio, contentMode: .fit)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { viewfinderFrame = $0 }
        .clipped()
        .animation(.easeOut(duration: 0.2), value: model.isLocked)
        .animation(.snappy(duration: 0.25), value: model.effectiveAspect)
        .accessibilityHint("Tap to focus; touch and hold to lock focus and exposure; swipe to change roll")
    }

    private var viewfinderTouches: some View {
        ViewfinderTouchSurface(
            onTap: { point, size in
                if dial != nil { withAnimation(.snappy(duration: 0.2)) { dial = nil } }
                if model.focus(atViewPoint: point, viewSize: size) {
                    focusTap = (point, (focusTap?.id ?? 0) + 1)
                }
            },
            onHold: { point, size in
                if model.focus(atViewPoint: point, viewSize: size, lock: true) {
                    focusTap = (point, (focusTap?.id ?? 0) + 1)
                    lockFeedback += 1
                }
            },
            canAdjustExposure: { focusTap != nil && !model.isManual },
            onExposureDrag: { dy in
                guard let dy, let start = exposureDragStart else { exposureDragStart = nil; return }
                // A finger's width up is about a third of a stop brighter; ±2 EV either way.
                let ev = min(max(start - Float(dy) / 80, -2), 2)
                let stepped = (ev * 10).rounded() / 10
                if stepped != model.exposureBias {
                    if (stepped == 0) != (model.exposureBias == 0) { exposureTicks += 1 }
                    model.exposureBias = stepped
                }
            },
            onExposureDragBegan: { exposureDragStart = model.exposureBias },
            onSwipe: { t in
                if abs(t.height) > max(35, abs(t.width)), viewfinderFrame.width <= viewfinderFrame.height {
                    toggleFilms(t.height < 0)
                    return
                }
                guard abs(t.width) > 60, abs(t.width) > abs(t.height) * 1.5 else { return }
                withAnimation(.snappy) { model.selectStock(offset: t.width < 0 ? 1 : -1) }
            },
            onPinch: { zoomingIn in Task { await model.pinchLens(zoomingIn: zoomingIn) } }
        )
        .sensoryFeedback(.impact(weight: .medium), trigger: lockFeedback)
        .sensoryFeedback(.selection, trigger: exposureTicks)
    }

    /// Touch and hold the film to see the scene without it (the viewfinder's own hold locks focus).
    private func compareWhileHeld(_ pressing: Bool) {
        compareTask?.cancel()
        if pressing {
            compareTask = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { model.isComparing = true }
            }
        } else {
            model.isComparing = false
        }
    }

    private var evText: String {
        if model.isManual { return "M " + meterText }
        return abs(model.exposureBias) < 0.05 ? "±0.0 EV" : String(format: "%+.1f EV", model.exposureBias)
    }

    /// Manual mode's meter: how far from the camera's idea of a good exposure, in stops.
    private var meterText: String {
        let offset = model.readout?.offset ?? 0
        return abs(offset) < 0.05 ? "0.0" : String(format: "%+.1f", offset).replacingOccurrences(of: "-", with: "−")
    }

    @ViewBuilder private var rawBadge: some View {
        let title = model.isFront ? "HEIF" : (model.availableKinds.isEmpty ? "—" : (model.rawKind == .proRAW ? "ProRAW" : "RAW"))
        let label = Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Em.ink).lineLimit(1).minimumScaleFactor(0.4).padding(.horizontal, 8).padding(.vertical, 6)
            .frame(minWidth: Em.tapMin, minHeight: Em.tapMin).contentShape(.rect)
        if !model.isFront && model.availableKinds.count > 1 {
            Button(action: switchRawKind) { label }.buttonStyle(.plain)
                .accessibilityLabel("Format, \(title)")
                .accessibilityHint("Switch to \(model.rawKind == .proRAW ? "Bayer RAW" : "Apple ProRAW")")
        } else {
            label.accessibilityLabel(title == "—" ? "Format unavailable" : "Format, \(title)")
        }
    }

    private func switchRawKind() {
        let kinds = model.availableKinds
        if let i = kinds.firstIndex(of: model.rawKind) { model.rawKind = kinds[(i + 1) % kinds.count] }
    }

    /// Errors and debug-only camera details.
    @ViewBuilder private var statusLine: some View {
        if case .starting = model.status {
            ProgressView("Preparing camera")
        }
        if case .failed(let message) = model.status {
            Label(message, systemImage: "exclamationmark.circle").font(Em.callout)
                .padding(6).background(Em.surface, in: .rect(cornerRadius: Em.radiusSm))
            if !model.accessDenied && model.info == nil {
                Button("Open Library") { tab = .library }.buttonStyle(EmButtonStyle(kind: .standard))
            }
            if model.accessDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { openURL(url) }.buttonStyle(EmButtonStyle(kind: .standard))
            }
        }
        if let pending = model.filmRequests.pending {
            HStack {
                ProgressView("Preparing \(model.catalogue?.stock(pending.target)?.name ?? "film")")
                if let current = model.stock, model.luts[current] != nil {
                    Button("Cancel") { model.cancelFilmRequest() }.frame(minHeight: Em.tapMin)
                }
            }
        } else if model.filmRequests.failed != nil {
            Button("Film unavailable. Retry") { model.retryFilm() }.buttonStyle(EmButtonStyle(kind: .standard))
        }
        if showingDebug, let renderer = model.renderer, let info = model.info {
            ViewfinderStatsView(renderer: renderer, info: info, startup: model.startup, launchTime: model.launchTime)
            // Orientation readout, for checking poses on iPhone Duo.
            Text(String(format: "%@ · preview %.0f° · capture %.0f° · portrait %.0f° · %@%@",
                        model.isFront ? "front" : "rear", model.previewRotationAngle, model.captureRotationAngle,
                        model.portraitRotationAngle, model.rearFacesUser ? "rear faces you" : "rear faces away",
                        (model.isFront || model.rearFacesUser) ? " · mirrored" : ""))
                .font(Em.edge).foregroundStyle(Em.inkMuted)
            Text("cameras \(occlusions.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" }.joined(separator: " · ")) · finder \(Int(viewfinderFrame.minX)),\(Int(viewfinderFrame.minY)) \(Int(viewfinderFrame.width))×\(Int(viewfinderFrame.height))")
                .font(Em.edge).foregroundStyle(Em.inkMuted)
            ForEach(Array(model.switchLog.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 10, design: .monospaced)).foregroundStyle(Em.inkMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Apple Intelligence's three films for the scene; tap one to load it.
    @ViewBuilder private var suggestionPanel: some View {
        if !model.suggestions.isEmpty || model.suggestionError != nil {
            VStack(alignment: .leading, spacing: Em.space2) {
                HStack {
                    Label("Suggested for this scene", systemImage: "sparkles").font(Em.label).foregroundStyle(Em.amberInk)
                    Spacer()
                    Button { withAnimation(.easeOut(duration: 0.2)) { model.clearSuggestions() } } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(Em.inkMuted)
                            .frame(width: 32, height: 32)
                    }
                    .accessibilityLabel("Dismiss suggestions")
                }
                ForEach(model.suggestions) { suggestion in
                    if let stock = model.catalogue?.stock(suggestion.stockID) {
                        Button {
                            choose(stock)
                        } label: {
                            HStack(spacing: Em.space3) {
                                swatch(stock).frame(width: 36, height: 36).clipShape(.circle)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: Em.space2) {
                                        Text(stock.shortName).font(Em.headline)
                                        if stock.isSpectral { SpectralMark() }
                                    }
                                    Text(suggestion.reason).font(Em.callout).foregroundStyle(Em.inkMuted).lineLimit(2)
                                }
                                Spacer(minLength: 0)
                                Text(stock.id == model.stock?.id ? "Loaded" : (model.bagIDs.contains(stock.id) ? "In bag" : "Load")).emEdge()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(stock.name). \(suggestion.reason)")
                        .accessibilityHint("Load this film")
                    }
                }
                if let error = model.suggestionError { Text(error).font(Em.callout).foregroundStyle(Em.danger) }
            }
            .padding(Em.space3)
            .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
            .transition(.opacity)
        }
    }

    /// A film's live swatch (paused while another tab covers the camera).
    @ViewBuilder private func swatch(_ stock: Stock) -> some View {
        if let liveTiles { LiveTile(hub: liveTiles, stock: stock, isActive: tab == .camera) } else { Em.surfaceRaised }
    }

    private var shutter: some View {
        EmShutter(busy: model.isCapturing, cancel: model.countdown != nil, haptics: model.shutterHaptics) { Task { await model.shutterPressed() } }
            .disabled(model.countdown == nil && !model.canShoot)
    }

    private var latestPending: Bool {
        guard let url = model.lastShot else { return false }
        return model.pendingFrames.contains(Shot(dng: url).id)
    }

    private var rollButton: some View {
        Button { tab = .roll } label: {
            Group {
                if let image = lastThumbnail { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                else { Image(systemName: "photo.on.rectangle").font(.title2).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .frame(width: 48, height: 48)
            .clipShape(.rect(cornerRadius: Em.radiusSm))
            .overlay(RoundedRectangle(cornerRadius: Em.radiusSm).strokeBorder(lastThumbnail == nil ? .clear : Em.lineStrong, lineWidth: 1))
            .overlay { if latestPending { ProgressView().tint(.white).padding(4).background(.black.opacity(0.8), in: .circle) } }
        }
        .accessibilityLabel("Roll")
        .accessibilityValue("Frame \(model.frameCounter.next) of \(model.frameCounter.capacity)" + (latestPending ? ", developing" : ""))
    }

    // MARK: Control groups (every layout)

    /// Dedicated exposure column on wide and folded screens.
    private func settingsGroup(_ axis: Axis) -> some View {
        let compact = axis == .horizontal
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            Spacer(minLength: 0)
            settingsMenu()
            Spacer(minLength: 0)
            Button { withAnimation(.snappy(duration: 0.25)) { model.cycleAspect() } } label: {
                Text(model.effectiveAspect.rawValue)
                    .font(.system(size: compact ? 14 : 16, weight: .medium).width(.condensed).monospacedDigit())
                    .foregroundStyle(Em.amber)
                    .frame(width: compact ? 48 : 64, height: compact ? 30 : 38)
                    .overlay(RoundedRectangle(cornerRadius: compact ? 7 : 8).strokeBorder(Em.amber, lineWidth: 1.5))
                    .frame(minWidth: compact ? 52 : nil, minHeight: Em.tapMin)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(model.waistLevel)
            .accessibilityLabel("Picture shape, \(model.effectiveAspect.rawValue)")
            .accessibilityHint("Changes the shape. Each photo is saved with this crop; Develop can change it")
            Spacer(minLength: 0)
            Button { withAnimation(.snappy(duration: 0.2)) { model.setManual(!model.isManual); if !model.isManual { dial = nil } } } label: {
                SideReadout(title: nil, value: model.isManual ? "MANUAL" : "AUTO", compact: compact)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isManual ? "Manual exposure" : "Auto exposure")
            .accessibilityHint(model.isManual ? "Switch to auto exposure" : "Switch to manual ISO and shutter speed")
            Spacer(minLength: 0)
            Button { openManualDial(.iso) } label: {
                SideReadout(title: "ISO", value: isoText, active: dial == .iso, dimmed: model.readout == nil, compact: compact)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("ISO \(isoText)")
            .accessibilityHint(model.isManual ? "Adjust ISO" : "Switch to manual exposure and adjust ISO")
            Spacer(minLength: 0)
            Button { openManualDial(.shutter) } label: {
                SideReadout(title: "SS", value: shutterValueText, active: dial == .shutter, dimmed: model.readout == nil, compact: compact)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shutter speed \(shutterValueText)")
            .accessibilityHint(model.isManual ? "Adjust shutter speed" : "Switch to manual exposure and adjust shutter speed")
            Spacer(minLength: 0)
        }
    }

    /// ISO or shutter: switches to manual (from what the camera is doing now) and opens its dial;
    /// a second tap closes it.
    private func openManualDial(_ which: Dial) {
        withAnimation(.snappy(duration: 0.25)) {
            if dial == which { dial = nil; return }
            model.setManual(true)
            dial = which
        }
    }

    private var isoText: String {
        if let m = model.manual { return "\(Int(m.iso))" }
        return model.readout.map { "\(Int($0.iso.rounded()))" } ?? "–"
    }

    private var shutterValueText: String {
        if let m = model.manual { return ExposureStops.shutterLabel(m.seconds) }
        return model.readout.map { ExposureStops.shutterLabel($0.seconds) } ?? "–"
    }

    /// Opens the dedicated Camera Settings sheet (guides, format, grain, timer, haptics, diagnostics, sections).
    private func settingsMenu() -> some View {
        Button { showingSettings = true } label: {
            Image(systemName: "slider.horizontal.3").font(.title3).foregroundStyle(Em.ink)
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Camera settings")
    }

    /// Flip, the lenses and flash. Down a column: flip at the top, the longest lens above, flash
    /// at the bottom. Across a phone's picture, on dark circles: flash · .5 1× · flip.
    private func lensGroup(_ axis: Axis) -> some View {
        let across = axis == .horizontal
        let layout = across ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        let lenses = model.info?.lenses ?? [.wide]
        return layout {
            if across {
                flashButton(onPicture: true)
            } else {
                flipButton(onPicture: false)
            }
            Spacer(minLength: Em.space4)
            if lenses.count > 1 && !model.isFront {
                let row = across ? AnyLayout(HStackLayout(spacing: 2)) : AnyLayout(VStackLayout(spacing: Em.space3))
                row {
                    ForEach(across ? lenses : lenses.reversed(), id: \.self) { lens in
                        lensButton(lens, onPicture: across)
                    }
                }
                .padding(.horizontal, across ? 3 : 0)
                .background(across ? Color.black.opacity(0.2) : .clear, in: .capsule)
                .animation(.snappy(duration: 0.2), value: model.info?.lens)
                .sensoryFeedback(.selection, trigger: model.info?.lens)
            }
            Spacer(minLength: Em.space4)
            if across { flipButton(onPicture: true) } else { flashButton(onPicture: false) }
        }
        .frame(maxWidth: across ? .infinity : nil, maxHeight: across ? nil : .infinity)
    }

    private func lensButton(_ lens: Lens, onPicture: Bool) -> some View {
        let on = lens == model.info?.lens
        let size: CGFloat = onPicture ? (on ? 38 : 30) : (on ? 46 : 40)
        return Button { Task { await model.setLens(lens) } } label: {
            Text(on ? lens.rawValue : lens.rawValue.replacingOccurrences(of: "×", with: ""))
                .font(.system(size: onPicture ? (on ? 13 : 12) : (on ? 16 : 15), weight: onPicture ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(onPicture && on ? Em.amber : Em.ink)
                .frame(width: size, height: size)
                .background(onPicture ? Color.black.opacity(0.45) : (on ? Em.surfaceRaised : .clear), in: .circle)
                .frame(width: onPicture ? Em.tapMin : 48, height: onPicture ? Em.tapMin : 48)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(lens == .wide ? "Main camera" : "Ultra wide")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func flipButton(onPicture: Bool) -> some View {
        Button { Task { await model.flipCamera() } } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: onPicture ? 17 : 20, weight: .medium))
                .foregroundStyle(Em.ink)
                .opacity(model.isFlipping ? 0.4 : 1)
                .rotationEffect(.degrees(model.isFront ? 180 : 0))
                .animation(.snappy, value: model.isFront)
                .frame(width: Em.tapMin, height: Em.tapMin)
                .background(onPicture ? Em.scrim : .clear, in: .circle)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(model.isFlipping)
        .sensoryFeedback(.selection, trigger: model.isFront)
        .accessibilityLabel(model.isFront ? "Switch to the main camera" : "Switch to the front camera")
    }

    private func flashButton(onPicture: Bool) -> some View {
        Button { model.cycleFlash() } label: {
            Image(systemName: model.flash.symbol)
                .font(.system(size: onPicture ? 16 : 18, weight: .medium))
                .foregroundStyle(model.flash != .off ? Em.amber : Em.ink)
                .frame(width: Em.tapMin, height: Em.tapMin)
                .background(onPicture ? Em.scrim : .clear, in: .circle)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Flash \(model.flash.rawValue)")
    }

    /// The films, or the dial being set in their place. `thickness`: the column's width, or the
    /// row's height.
    private func filmsOrDial(_ axis: Axis, thickness: CGFloat) -> some View {
        Group {
            if let dial { dialPanel(dial, axis) } else { filmStrip(axis, thickness: thickness) }
        }
        .transition(.opacity)
    }

    /// The films in the bag after a + that opens the shelf: down a column, or along a row. Tap
    /// one to load it; touch and hold the loaded one to see the scene without film.
    private func filmStrip(_ axis: Axis, thickness: CGFloat) -> some View {
        let across = axis == .horizontal
        // Down a column the tiles are as wide as it; along a row, as tall as it.
        let tileHeight = across ? thickness : (thickness * 0.66).rounded()
        let tileWidth: CGFloat? = across ? (thickness * 1.45).rounded() : nil
        let band: CGFloat = across ? 20 : 24
        let layout = across ? AnyLayout(HStackLayout(spacing: Em.space2)) : AnyLayout(VStackLayout(spacing: Em.space3))
        return ScrollViewReader { proxy in
            ScrollView(across ? .horizontal : .vertical, showsIndicators: false) {
                layout {
                    Button { tab = .shelf } label: {
                        Image(systemName: "plus")
                            .font(.system(size: across ? 22 : 24, weight: .regular))
                            .foregroundStyle(Em.amber)
                            .frame(width: across ? thickness : nil)
                            .frame(maxWidth: across ? nil : .infinity)
                            .frame(height: tileHeight)
                            .background(Em.surfaceRaised, in: .rect(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("All films")
                    .accessibilityHint("Opens the shelf")

                    ForEach(Array(model.bag.enumerated()), id: \.element.id) { index, stock in
                        filmTile(stock, index: index, height: tileHeight, band: band)
                            .frame(width: tileWidth)
                    }
                }
                .padding(across ? .horizontal : .vertical, Em.space1)
            }
            .onChange(of: model.stock?.id, initial: true) { _, id in
                guard let id else { return }
                withAnimation(.snappy) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    /// One film in the strip. The loaded one isn't a button: touch and hold it to see the scene
    /// without film.
    @ViewBuilder private func filmTile(_ stock: Stock, index: Int, height: CGFloat, band: CGFloat) -> some View {
        let on = index == model.stockIndex
        let tile = FilmTile(name: stock.shortName, accent: Em.groupDot(stock.group), selected: on,
                            spectral: stock.isSpectral, height: height, bandWidth: band) { swatch(stock) }
        if on {
            tile
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(model.isComparing ? Em.amber : .clear, lineWidth: 2))
                .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
                .onTapGesture {
                    if model.filmRequests.pending != nil && model.luts[stock] != nil { model.cancelFilmRequest() }
                }
                .id(stock.id)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(stock.name)\(stock.isSpectral ? ", spectral" : ""), loaded")
                .accessibilityValue(model.isComparing ? "Unfiltered" : "Film applied")
                .accessibilityAction(named: model.isComparing ? "Restore film" : "Show unfiltered") {
                    model.isComparing.toggle()
                }
                .accessibilityAddTraits(.isSelected)
        } else {
            Button { withAnimation(.snappy) { model.load(stock) } } label: { tile }
                .buttonStyle(.plain)
                .id(stock.id)
                .accessibilityLabel("Load \(stock.name)" + (stock.isSpectral ? ", spectral" : ""))
        }
    }

    /// In place of the films while setting exposure, ISO or shutter: the lock (exposure only) or
    /// the dial's name, the ruler, then reset (or back to auto) and done. Down a column, or
    /// along a row.
    private func dialPanel(_ which: Dial, _ axis: Axis) -> some View {
        let across = axis == .horizontal
        let layout = across ? AnyLayout(HStackLayout(spacing: Em.space3)) : AnyLayout(VStackLayout(spacing: Em.space3))
        return layout {
            if which == .bias && !model.isManual {
                Button { model.toggleLock() } label: {
                    Image(systemName: model.isLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(model.isLocked ? Em.onAmber : Em.amber)
                        .frame(width: 52, height: 52)
                        .background(model.isLocked ? Em.amber : Em.surfaceRaised, in: .rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .medium), trigger: model.isLocked)
                .accessibilityLabel(model.isLocked ? "Unlock focus and exposure" : "Lock focus and exposure")
            } else {
                Text(which == .iso ? "ISO" : (which == .shutter ? "SHUTTER" : "METER"))
                    .font(.system(size: 13, weight: .medium).width(.condensed)).tracking(1)
                    .foregroundStyle(Em.amber)
                    .frame(minWidth: 52, minHeight: 52)
            }

            dial(for: which, axis: axis)
                .frame(maxWidth: across ? .infinity : nil, maxHeight: across ? nil : .infinity)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                             .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                     startPoint: across ? .leading : .top, endPoint: across ? .trailing : .bottom))

            HStack(spacing: Em.space2) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if which == .bias { model.exposureBias = 0 } else { model.setManual(false); dial = nil }
                    }
                } label: {
                    Group {
                        if which == .bias { Image(systemName: "plusminus") } else { Text("AUTO").font(.system(size: 13, weight: .semibold).width(.condensed)) }
                    }
                    .foregroundStyle(Em.amber)
                    .frame(width: Em.tapMin, height: Em.tapMin)
                    .background(Em.surfaceRaised, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(which == .bias ? "Reset exposure" : "Back to auto exposure")
                Button { withAnimation(.snappy(duration: 0.2)) { dial = nil } } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Em.ink)
                        .frame(width: Em.tapMin, height: Em.tapMin)
                        .background(Em.surfaceRaised, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Done")
            }
        }
    }

    @ViewBuilder private func dial(for which: Dial, axis: Axis) -> some View {
        switch which {
        case .bias:
            let stops = ExposureStops.bias
            RulerDial(stops: stops, index: min(max(Int((model.exposureBias * 10).rounded()) + 20, 0), stops.count - 1),
                      label: "Exposure compensation", axis: axis, onChange: { model.exposureBias = Float(stops[$0].value) },
                      onReset: { model.exposureBias = 0 })
        case .iso:
            let stops = ExposureStops.iso(in: model.readout?.isoRange)
            RulerDial(stops: stops, index: ExposureStops.index(stops, of: Double(model.manual?.iso ?? 100)),
                      label: "ISO", axis: axis, onChange: { i in model.manual?.iso = Float(stops[i].value) })
        case .shutter:
            let stops = ExposureStops.shutter(in: model.readout?.secondsRange)
            RulerDial(stops: stops, index: ExposureStops.index(stops, of: model.manual?.seconds ?? 1.0 / 125),
                      label: "Shutter speed", axis: axis, onChange: { i in model.manual?.seconds = stops[i].value })
        }
    }

    /// The exposure tile, the shutter, the loaded film and the roll. Down a column (in that
    /// order); or along a row: roll (and the film, given room) · shutter, centred · exposure.
    @ViewBuilder private func shutterGroup(_ axis: Axis, filmPill showsPill: Bool = false) -> some View {
        if axis == .vertical {
            VStack(spacing: 0) {
                exposureTile(compact: false)
                Spacer(minLength: Em.space4)
                shutter
                Spacer(minLength: Em.space4)
                filmPill
                Spacer(minLength: Em.space4)
                rollWithCount
            }
            .frame(maxHeight: .infinity)
        } else {
            HStack(spacing: Em.space4) {
                HStack(spacing: Em.space4) {
                    rollWithCount
                    if showsPill { filmPill.frame(maxWidth: 160) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                shutter
                exposureTile(compact: true)
                    .frame(width: 84)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    /// The exposure (EV; the meter in manual) over the RAW format. Tap the exposure for its dial.
    private func exposureTile(compact: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                guard !model.isManual else { return }
                withAnimation(.snappy(duration: 0.25)) { dial = dial == .bias ? nil : .bias }
            } label: {
                VStack(spacing: compact ? 0 : 2) {
                    Text(model.isManual ? meterText : biasText)
                        .font(.system(size: compact ? 17 : 20, weight: .medium).width(.condensed).monospacedDigit())
                    if model.isManual {
                        Text("METER").font(Em.edge).tracking(1)
                    }
                }
                .foregroundStyle(dial == .bias ? Em.onAmber : Em.amber)
                .frame(maxWidth: .infinity, minHeight: compact ? Em.tapMin : 60)
                .background(dial == .bias ? Em.amber : .clear)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isManual ? "Meter, \(meterText) stops" : "Exposure compensation, \(evText)")
            .disabled(model.isManual)
            .accessibilityRemoveTraits(model.isManual ? .isButton : [])
            .accessibilityHint(model.isManual ? "" : "Opens the exposure dial")

            rawBadge.frame(maxWidth: .infinity, minHeight: compact ? Em.tapMin : 52)
        }
        .background(Em.surfaceRaised)
        .clipShape(.rect(cornerRadius: 14))
    }

    /// The roll, with the frame count on its lower edge.
    private var rollWithCount: some View {
        rollButton
            .overlay(alignment: .bottom) {
                let c = model.frameCounter
                Text("\(c.next)/\(c.capacity)").font(Em.edge).foregroundStyle(Em.ink)
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .frame(maxWidth: 72)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Em.scrim, in: .capsule)
                    .offset(y: 8)
                    .allowsHitTesting(false)
            }
    }

    private var biasText: String {
        abs(model.exposureBias) < 0.05 ? "0.0" : String(format: "%+.1f", model.exposureBias).replacingOccurrences(of: "-", with: "−")
    }

    /// The loaded film, as a pill with its shelf colour. Tap to show the films; touch and hold to
    /// see the scene without film.
    private var filmPill: some View {
        let accent = model.stock.map { Em.groupDot($0.group) } ?? Em.inkMuted
        return HStack(spacing: 0) {
            accent.frame(width: 10)
            Text(model.stock?.shortName ?? "Film")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.black)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, Em.space2)
                .frame(maxWidth: .infinity)
        }
        .frame(height: Em.tapMin)
        .background(.white)
        .clipShape(.capsule)
        .overlay(Capsule().strokeBorder(model.isComparing ? Em.amber : .clear, lineWidth: 2))
        .contentShape(.capsule)
        .onTapGesture { withAnimation(.snappy(duration: 0.25)) { dial = nil } }
        .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Film, \(model.stock?.name ?? "none")")
        .accessibilityValue(model.isComparing ? "Unfiltered" : "Film applied")
        .accessibilityAction(named: model.isComparing ? "Restore film" : "Show unfiltered") {
            model.isComparing.toggle()
        }
    }

    /// The fold, labelled with the hinge angle (and waist-level when it's half open).
    private var creaseLabel: some View {
        Text(model.waistLevel
             ? "Waist-level · hinge \(Int((model.hingeAngle * 180 / .pi).rounded()))°"
             : "Hinge \(Int((model.hingeAngle * 180 / .pi).rounded()))°")
            .emEdge()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Em.surface)
            .overlay(alignment: .top) { Em.line.frame(height: 1) }
            .overlay(alignment: .bottom) { Em.line.frame(height: 1) }
            .accessibilityHidden(true)
    }
}

/// Rule-of-thirds lines.
struct ThirdsGrid: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        for i in 1...2 {
            let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
            p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
            p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        return p
    }
}

/// M2 debug overlay: is the viewfinder keeping up, and what colour do frames arrive in?
private struct ViewfinderStatsView: View {
    let renderer: LivePreviewRenderer
    let info: CameraInfo
    let startup: CameraModel.StartupTimes
    let launchTime: CFTimeInterval

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let s = renderer.stats()
            VStack(alignment: .trailing, spacing: 1) {
                Text(String(format: "cam %.0f · draw %.0f fps", s.cameraFPS, s.drawFPS))
                Text(String(format: "gpu %.2f ms · cb %.2f ms", s.gpuMs, s.callbackMs))
                Text("drop \(s.droppedTotal) (late \(s.droppedLate), no-buf \(s.droppedNoBuffers))")
                Text("\(Int(s.frameSize.width))×\(Int(s.frameSize.height)) \(info.activeColorSpace.label)")
                Text("format: " + info.supportedColorSpaces.map(\.label).joined(separator: " "))
                Text(String(format: "start cam %.1f · frame %.1f · luts %.1f s",
                            startup.camera ?? -1,
                            s.firstFrameAt.map { $0 - launchTime } ?? -1,
                            startup.luts ?? -1))
            }
            .font(.caption2.monospaced())
            .padding(6)
            .background(.black.opacity(0.5), in: .rect(cornerRadius: 6))
        }
    }
}

private extension View {
    /// Records this view's frame (the camera screen's space) under `key`.
    func measured(_ key: String, into frames: Binding<[String: CGRect]>) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .named("cameraScreen")) } action: { frames.wrappedValue[key] = $0 }
    }

    /// Steps the ends of a column clear of any camera over them (the inner display's
    /// under-display camera while it's on): content starts below it, or ends above it.
    func columnClear(_ key: String, frames: [String: CGRect], occlusions: [CGRect]) -> some View {
        var top: CGFloat = 0, bottom: CGFloat = 0
        if let f = frames[key] {
            for region in occlusions {
                let hit = region.intersection(f)
                guard !hit.isNull, hit.width > 1, hit.height > 1 else { continue }
                if hit.midY < f.midY { top = max(top, hit.maxY - f.minY) } else { bottom = max(bottom, f.maxY - hit.minY) }
            }
        }
        return padding(.top, min(top, 120)).padding(.bottom, min(bottom, 120))
    }
}

/// `-EmulsionFakeSize 1000x703` (launch argument) lays the camera out at that size, scaled to
/// fit: the inner display's wide layout on a simulator or another iPhone. Screenshots and UI checks.
private struct FakeScreenSize: ViewModifier {
    private static let size: CGSize? = {
        let parts = (UserDefaults.standard.string(forKey: "EmulsionFakeSize") ?? "").split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : nil
    }()

    func body(content: Content) -> some View {
        if let size = Self.size {
            GeometryReader { geo in
                let k = min(geo.size.width / size.width, geo.size.height / size.height)
                content
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(k)
                    .frame(width: geo.size.width, height: geo.size.height)
            }
        } else {
            content
        }
    }
}
