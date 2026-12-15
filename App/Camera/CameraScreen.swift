import AVFoundation
import AVKit
import SwiftUI

/// The app: Camera, Shelf and Roll behind one floating tab bar (Emulsion design). The camera
/// stays mounted so its session and the shelf's live tiles keep running; it pauses its
/// viewfinder while another tab is showing.
struct RootView: View {
    @State private var model = CameraModel()
    /// `-EmulsionStartTab roll` (launch argument) opens on another tab: screenshots and UI checks.
    @State private var tab = EmTab(rawValue: UserDefaults.standard.string(forKey: "EmulsionStartTab")?.capitalized ?? "") ?? .camera
    @State private var shelfPreviews: ShelfPreviews?
    @State private var liveTiles: LiveTiles?
    @State private var hidesTabBar = false

    var body: some View {
        ZStack(alignment: .bottom) {
            CameraScreen(model: model, liveTiles: liveTiles, tab: $tab)
                .environment(\.colorScheme, .dark)
                .modifier(FakeScreenSize())

            if tab != .camera {
                Group {
                    if tab == .shelf, let catalogue = model.catalogue, let previews = shelfPreviews {
                        ShelfView(catalogue: catalogue, bagIDs: model.bagIDs, current: model.stock?.id,
                                  previews: previews, live: liveTiles, embedded: true,
                                  onAddToBag: { model.addToBag($0, replacing: $1) }) { stock in
                            withAnimation(.snappy) { model.load(stock) }
                            tab = .camera
                        }
                    } else if tab == .roll {
                        RollView(model: model, embedded: true)
                    } else if tab == .library {
                        LibraryView(model: model)
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if !hidesTabBar { EmTabBar(selection: $tab).padding(.bottom, Em.space2) }
                }
                .onPreferenceChange(HidesTabBarKey.self) { hidesTabBar = $0 }
                .transition(.opacity)
            }
        }
        .task {
            shelfPreviews = ShelfPreviews(renderer: model.renderer)
            liveTiles = LiveTiles(renderer: model.renderer)
            await model.start()
        }
        .task { await model.pollExposure() }
    }
}

struct CameraScreen: View {
    @Bindable var model: CameraModel
    let liveTiles: LiveTiles?
    @Binding var tab: EmTab
    @State private var lastThumbnail: CGImage?
    @State private var showingDebug = false
    @State private var showingSettings = false
    @State private var showingFilmDrawer = false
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
                lastThumbnail = await Thumbnails.load(newest.isDeveloped ? newest.jpeg : newest.dng, maxPixels: 160)
            } else {
                lastThumbnail = nil
            }
        }
    }

    // MARK: Layouts

    /// Single-display layout:
    /// - Landscape (iPhone Duo unfolded flat): two-pane `wideLayout`.
    /// - Short portrait (iPhone Duo closed outer display ~678 pt tall, or Split View):
    ///   full-width optical viewfinder sits beneath floating top & bottom gradient scrims so the
    ///   picture is never shrunk horizontally, top controls clear the outer front camera via
    ///   `chromeClearance`, and EV/Film drawers float without resizing the viewfinder.
    /// - Tall portrait (standard iPhone): clean stacked top bar, viewfinder, telemetry, and deck.
    @ViewBuilder private func singleDisplay(size: CGSize) -> some View {
        if size.width > size.height {
            wideLayout(size: size)
        } else {
            let fullWidth = max(size.width - Em.space4, 1)
            let pictureHeight = fullWidth / model.effectiveAspect.portraitRatio
            let overlayMode = pictureHeight + 250 > size.height

            if overlayMode {
                closedDuoPortrait(size: size)
            } else {
                VStack(spacing: Em.space3) {
                    portraitTopBar(compact: false)

                    VStack(spacing: Em.space2) {
                        viewfinder(chrome: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        telemetryStrip
                    }
                    .frame(maxHeight: .infinity)

                    statusLine
                    suggestionPanel

                    if let dial {
                        portraitDialDrawer(dial)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    } else if showingFilmDrawer {
                        portraitFilmDrawer
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    VStack(spacing: Em.space3) {
                        portraitSecondaryRow
                        portraitShutterRow(compact: false)
                        EmTabBar(selection: $tab)
                    }
                    .frame(maxWidth: 520)
                }
                .padding(.horizontal, Em.space4)
                .padding(.vertical, Em.space2)
                .animation(.easeOut(duration: 0.22), value: dial)
                .animation(.easeOut(duration: 0.22), value: showingFilmDrawer)
            }
        }
    }

    /// Optimized portrait layout for iPhone Duo's shorter closed outer display (~678 pt tall):
    /// keeps the live optical viewfinder full-width (never letterboxed sideways), floats top &
    /// bottom chrome over soft scrims, steps top controls clear of the outer camera occlusion,
    /// and floats EV/Film drawers over the lower frame with zero viewfinder jump.
    private func closedDuoPortrait(size: CGSize) -> some View {
        let clear = chromeClearance
        return ZStack {
            // Full-width optical viewfinder anchored high so maximum glass stays visible above the deck.
            VStack(spacing: 0) {
                viewfinder(chrome: false)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Em.space2)
                    .padding(.top, Em.space1)
                Spacer(minLength: 0)
            }

            // Single-row floating top utility bar with ISO & SS in the center dead space
            // (no second telemetry row, no redundant film stock label; clears outer camera).
            VStack(spacing: 0) {
                portraitTopBar(compact: true, inlineExposure: true)
                    .padding(.leading, clear.topLeading)
                    .padding(.trailing, clear.topTrailing)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Em.space3)
            .padding(.top, max(Em.space2, clear.top + Em.space1))
            .background(alignment: .top) {
                LinearGradient(
                    stops: [
                        .init(color: Em.bg.opacity(0.76), location: 0),
                        .init(color: Em.bg.opacity(0.28), location: 0.65),
                        .init(color: Em.bg.opacity(0), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 76 + clear.top)
                .allowsHitTesting(false)
            }

            // Floating bottom thumb-zone deck + inline drawers over soft bottom scrim.
            VStack(spacing: Em.space2) {
                Spacer(minLength: 0)
                statusLine
                suggestionPanel

                if let dial {
                    portraitDialDrawer(dial)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else if showingFilmDrawer {
                    portraitFilmDrawer
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                portraitSecondaryRow
                portraitShutterRow(compact: true)
                EmTabBar(selection: $tab)
            }
            .padding(.horizontal, Em.space3)
            .padding(.bottom, Em.space2)
            .background(alignment: .bottom) {
                LinearGradient(
                    stops: [
                        .init(color: Em.bg.opacity(0), location: 0),
                        .init(color: Em.bg.opacity(0.72), location: 0.32),
                        .init(color: Em.bg.opacity(0.95), location: 0.72),
                        .init(color: Em.bg, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: (dial != nil || showingFilmDrawer) ? 310 : 210)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.2), value: dial)
        .animation(.easeOut(duration: 0.2), value: showingFilmDrawer)
    }

    /// Top utility bar: Settings · Aspect · Flash on left; optional center ISO/SS in closed mode;
    /// RAW · AUTO/MANUAL on right.
    private func portraitTopBar(compact: Bool = false, inlineExposure: Bool = false) -> some View {
        let gap: CGFloat = compact ? 5 : Em.space2
        return HStack(spacing: gap) {
            HStack(spacing: gap) {
                EmCircleButton(
                    symbol: "slider.horizontal.3",
                    label: "Camera settings",
                    size: compact ? 32 : 36,
                    hitSize: compact ? 36 : Em.tapMin
                ) {
                    showingSettings = true
                }
                EmUtilityChip(title: model.effectiveAspect.rawValue, mono: true, compact: compact) {
                    withAnimation(.easeOut(duration: 0.16)) { model.cycleAspect() }
                }
                .disabled(model.waistLevel)
                .accessibilityLabel("Aspect ratio \(model.effectiveAspect.rawValue)")

                EmCircleButton(
                    symbol: model.flash.symbol,
                    label: "Flash \(model.flash.rawValue)",
                    active: model.flash != .off,
                    size: compact ? 32 : 36,
                    hitSize: compact ? 36 : Em.tapMin
                ) {
                    model.cycleFlash()
                }
            }

            Spacer(minLength: 4)

            if inlineExposure {
                HStack(spacing: Em.space2) {
                    if model.isLocked {
                        Circle()
                            .fill(Em.amber)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("Exposure locked")
                    }
                    Button {
                        showingFilmDrawer = false
                        openManualDial(.iso)
                    } label: {
                        VStack(spacing: 0) {
                            Text("ISO")
                                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Em.inkMuted)
                            Text(isoText)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                                .foregroundStyle(dial == .iso ? Em.amber : Em.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(.horizontal, 4)
                        .frame(minHeight: 34)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("ISO \(isoText)")

                    Button {
                        showingFilmDrawer = false
                        openManualDial(.shutter)
                    } label: {
                        VStack(spacing: 0) {
                            Text("SS")
                                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Em.inkMuted)
                            Text(shutterValueText)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                                .foregroundStyle(dial == .shutter ? Em.amber : Em.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(.horizontal, 4)
                        .frame(minHeight: 34)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Shutter speed \(shutterValueText)")
                }

                Spacer(minLength: 4)
            }

            HStack(spacing: gap) {
                let canSwitchRaw = !model.isFront && model.availableKinds.count > 1
                Text(model.isFront ? "HEIF" : (model.rawKind == .proRAW ? "ProRAW" : "RAW"))
                    .font(Em.edge)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(canSwitchRaw ? Em.ink : Em.inkMuted)
                    .padding(.horizontal, compact ? Em.space2 : Em.space3)
                    .frame(minHeight: compact ? 30 : 32)
                    .background(Em.surfaceRaised, in: .capsule)
                    .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
                    .frame(minHeight: compact ? 36 : Em.tapMin)
                    .contentShape(.capsule)
                    .onTapGesture { if canSwitchRaw { switchRawKind() } }
                    .onLongPressGesture { showingDebug.toggle() }
                    .accessibilityLabel(model.isFront ? "HEIF" : (model.rawKind == .proRAW ? "Apple ProRAW" : "Bayer RAW"))
                    .accessibilityAddTraits(.isButton)

                EmUtilityChip(
                    title: model.isManual ? (inlineExposure ? "MAN" : "MANUAL") : "AUTO",
                    mono: true,
                    filled: true,
                    compact: compact
                ) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        model.setManual(!model.isManual)
                        if !model.isManual && (dial == .iso || dial == .shutter) { dial = nil }
                    }
                }
                .accessibilityLabel(model.isManual ? "Manual exposure" : "Auto exposure")
            }
        }
    }

    /// Quiet telemetry strip below the viewfinder: ISO & SS on left; AE/AF lock dot & active stock on right.
    private var telemetryStrip: some View {
        HStack {
            HStack(spacing: Em.space3) {
                Button {
                    showingFilmDrawer = false
                    openManualDial(.iso)
                } label: {
                    HStack(spacing: Em.space1) {
                        Text("ISO").emEdge(Em.inkMuted)
                        Text(isoText).emEdge(dial == .iso ? Em.amber : Em.ink)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("ISO \(isoText)")

                Button {
                    showingFilmDrawer = false
                    openManualDial(.shutter)
                } label: {
                    HStack(spacing: Em.space1) {
                        Text("SS").emEdge(Em.inkMuted)
                        Text(shutterValueText).emEdge(dial == .shutter ? Em.amber : Em.ink)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Shutter speed \(shutterValueText)")
            }

            Spacer(minLength: Em.space2)

            HStack(spacing: Em.space2) {
                if model.isLocked {
                    Circle()
                        .fill(Em.amber)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("Exposure locked")
                }
                Text(model.stock?.shortName ?? "Film")
                    .emEdge(Em.amber)
                    .onLongPressGesture(minimumDuration: 0.25, perform: {}, onPressingChanged: compareWhileHeld)
                    .accessibilityHint("Touch and hold to compare without film")
            }
        }
        .padding(.horizontal, Em.space1)
    }

    /// Progressive disclosure inline drawer for EV, ISO, or Shutter Speed.
    private func portraitDialDrawer(_ which: Dial) -> some View {
        let title: String
        let readoutValue: String
        switch which {
        case .bias:
            title = "Exposure"
            readoutValue = "\(biasText) EV"
        case .iso:
            title = "ISO"
            readoutValue = isoText
        case .shutter:
            title = "Shutter"
            readoutValue = shutterValueText
        }
        return VStack(spacing: Em.space2) {
            HStack {
                HStack(spacing: Em.space2) {
                    Text(title).emEdge(Em.inkMuted)
                    Text(readoutValue).font(Em.readout).foregroundStyle(Em.amber)
                }
                Spacer()
                HStack(spacing: Em.space2) {
                    if which == .bias && !model.isManual {
                        Button { model.toggleLock() } label: {
                            Image(systemName: model.isLocked ? "lock.fill" : "lock.open")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(model.isLocked ? Em.amber : Em.inkMuted)
                                .frame(width: 32, height: 32)
                                .background(Em.surfaceRaised, in: .circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(model.isLocked ? "Unlock exposure" : "Lock exposure")
                    } else {
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                model.setManual(false)
                                dial = nil
                            }
                        } label: {
                            Text("AUTO")
                                .emEdge(Em.amber)
                                .padding(.horizontal, Em.space2)
                                .frame(height: 30)
                                .background(Em.surfaceRaised, in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { dial = nil }
                    } label: {
                        Text("Done")
                            .font(Em.labelSm.weight(.semibold))
                            .foregroundStyle(Em.onAmber)
                            .padding(.horizontal, Em.space3)
                            .frame(height: 30)
                            .background(Em.amber, in: .capsule)
                    }
                    .buttonStyle(TactileScaleStyle())
                }
            }

            dial(for: which, axis: .horizontal)
                .frame(height: 44)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.1),
                                             .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                                     startPoint: .leading, endPoint: .trailing))
        }
        .padding(Em.space3)
        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
    }

    /// Progressive disclosure inline Film Bag Tray: the 5 loaded stocks in the bag + Shelf shortcut.
    private var portraitFilmDrawer: some View {
        VStack(spacing: Em.space2) {
            HStack(spacing: Em.space1) {
                ForEach(Array(model.bag.enumerated()), id: \.element.id) { index, stock in
                    let on = index == model.stockIndex
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            model.stockIndex = index
                            showingFilmDrawer = false
                        }
                    } label: {
                        VStack(spacing: Em.space1) {
                            Capsule()
                                .fill(on ? Em.onAmber : Em.groupDot(stock.group))
                                .frame(height: 5)
                            Text(stock.shortName)
                                .font(Em.labelSm.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.72)
                        }
                        .foregroundStyle(on ? Em.onAmber : Em.ink)
                        .padding(.horizontal, Em.space1)
                        .padding(.vertical, Em.space2)
                        .frame(maxWidth: .infinity)
                        .background(on ? Em.amber : Em.surfaceRaised, in: .rect(cornerRadius: Em.radiusSm))
                    }
                    .buttonStyle(TactileScaleStyle())
                    .accessibilityLabel("Load \(stock.name)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }

            HStack {
                Text("BAG \(model.bag.count)/5").emEdge(Em.inkMuted)
                Spacer()
                Button {
                    showingFilmDrawer = false
                    tab = .shelf
                } label: {
                    HStack(spacing: 4) {
                        Text("All \(model.catalogue?.stocks.count ?? 72) films")
                            .font(Em.labelSm.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Em.amber)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, Em.space1)
        }
        .padding(Em.space2)
        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
    }

    /// Row 1 of thumb-zone deck: Lens switcher · Active Film Stock pill · EV trigger chip.
    private var portraitSecondaryRow: some View {
        let lenses = model.info?.lenses ?? [.wide]
        return HStack(spacing: Em.space2) {
            if lenses.count > 1 && !model.isFront {
                HStack(spacing: Em.space1) {
                    ForEach(lenses, id: \.self) { lens in
                        let on = lens == model.info?.lens
                        Button { Task { await model.setLens(lens) } } label: {
                            Text(on ? lens.rawValue : lens.rawValue.replacingOccurrences(of: "×", with: ""))
                                .font(Em.edge)
                                .foregroundStyle(on ? Em.amber : Em.inkMuted)
                                .padding(.horizontal, Em.space2)
                                .frame(minWidth: 36, minHeight: 34)
                                .background(on ? Em.surfaceHighest : Color.clear, in: .capsule)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isFlipping)
                        .accessibilityLabel(lens == .wide ? "Main camera" : "Ultra wide")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(Em.surfaceLow, in: .capsule)
                .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
                .sensoryFeedback(.selection, trigger: model.info?.lens)
            } else {
                Spacer().frame(width: 72)
            }

            Spacer(minLength: Em.space1)

            // Film Stock Pill — toggles inline Film Bag tray; long-press bypasses film
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    dial = nil
                    showingFilmDrawer.toggle()
                }
            } label: {
                HStack(spacing: Em.space2) {
                    Image(systemName: "film")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Em.amber)
                    Text(model.stock?.shortName ?? "Film")
                        .font(Em.label)
                        .foregroundStyle(Em.ink)
                        .lineLimit(1)
                    Image(systemName: showingFilmDrawer ? "chevron.down" : "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Em.inkMuted)
                }
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 36)
                .background(Em.surfaceRaised, in: .capsule)
                .overlay(Capsule().strokeBorder(showingFilmDrawer || model.isComparing ? Em.amber : Em.line, lineWidth: 1))
            }
            .buttonStyle(TactileScaleStyle())
            .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
            .accessibilityLabel("Film stock, \(model.stock?.name ?? "none")")
            .accessibilityHint("Opens film bag; hold to compare without film")

            Spacer(minLength: Em.space1)

            // EV Trigger Chip — toggles inline EV drawer
            Button {
                guard !model.isManual else {
                    openManualDial(.iso)
                    return
                }
                withAnimation(.easeOut(duration: 0.18)) {
                    showingFilmDrawer = false
                    dial = dial == .bias ? nil : .bias
                }
            } label: {
                HStack(spacing: Em.space1) {
                    Image(systemName: "plusminus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Em.amber)
                    Text(model.isManual ? meterText : biasText)
                        .font(Em.edge)
                        .foregroundStyle(dial == .bias ? Em.amber : Em.ink)
                }
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 36)
                .background(Em.surface, in: .capsule)
                .overlay(Capsule().strokeBorder(dial == .bias ? Em.amber : Em.line, lineWidth: 1))
            }
            .buttonStyle(TactileScaleStyle())
            .accessibilityLabel(model.isManual ? "Meter \(meterText)" : "Exposure \(evText)")
        }
    }

    /// Row 2 of thumb-zone deck: Roll thumbnail + counter · Tactile shutter · Flip camera.
    private func portraitShutterRow(compact: Bool = false) -> some View {
        let sideSize: CGFloat = compact ? 44 : 48
        return HStack {
            portraitRollPreview(size: sideSize)
                .frame(maxWidth: .infinity, alignment: .leading)
            EmShutter(
                busy: model.isCapturing || model.countdown != nil,
                hapticsEnabled: model.shutterHaptics,
                diameter: compact ? 72 : 80
            ) {
                Task { await model.shutterPressed() }
            }
            .disabled(!(model.info.map { $0.isFront || $0.availableKinds.contains(model.rawKind) } ?? false))
            EmCircleButton(
                symbol: "arrow.triangle.2.circlepath",
                label: model.isFront ? "Switch to main camera" : "Switch to front camera",
                size: sideSize
            ) {
                Task { await model.flipCamera() }
            }
            .disabled(model.isFlipping)
            .opacity(model.isFlipping ? 0.45 : 1)
            .sensoryFeedback(.selection, trigger: model.isFront)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, Em.space2)
    }

    private func portraitRollPreview(size: CGFloat = 48) -> some View {
        Button { tab = .roll } label: {
            let c = model.frameCounter
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let image = lastThumbnail {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    } else {
                        Em.surface
                    }
                }
                .frame(width: size, height: size)
                .clipShape(.rect(cornerRadius: Em.radiusMd))
                .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
                .overlay { if model.developing > 0 { ProgressView().tint(Em.ink) } }

                Text("\(max(c.next - 1, 0))/\(c.capacity)")
                    .font(.system(size: 9, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(Em.ink)
                    .padding(.horizontal, 4).padding(.vertical, 1.5)
                    .background(Em.surfaceLowest.opacity(0.9), in: .rect(cornerRadius: 4))
                    .padding(2)
            }
        }
        .buttonStyle(TactileScaleStyle())
        .accessibilityLabel("View current roll, \(max(model.frameCounter.next - 1, 0)) of \(model.frameCounter.capacity) frames")
    }

    /// Inner display folded horizontally (waist-level 6×6 when half-open, or tabletop):
    /// Entire upper tilted screen is dedicated exclusively to the optical viewfinder (no shaking
    /// taps up top); the fold strip shows passive camera telemetry; the stable lower base holds
    /// all interactive controls (utility bar, EV/Film strip, shutter deck, and tab bar).
    private func stackedPages(division d: CGRect, size: CGSize) -> some View {
        VStack(spacing: 0) {
            viewfinder()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) { statusOverlay }
                .padding(.horizontal, Em.space4)
                .padding(.vertical, Em.space2)
                .frame(height: max(d.minY, 160))

            creaseLabel.frame(height: max(d.height, 26))

            VStack(spacing: Em.space3) {
                portraitTopBar(compact: true)
                if let dial {
                    portraitDialDrawer(dial)
                        .transition(.opacity)
                } else {
                    portraitFilmDrawer
                        .transition(.opacity)
                }
                HStack(spacing: Em.space2) {
                    wideSecondaryRow
                    Button {
                        let timers = [0, 3, 10]
                        if let i = timers.firstIndex(of: model.selfTimer) {
                            model.selfTimer = timers[(i + 1) % timers.count]
                        } else {
                            model.selfTimer = 3
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "timer")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(model.selfTimer > 0 ? Em.onAmber : Em.amber)
                            Text(model.selfTimer > 0 ? "\(model.selfTimer)s" : "Off")
                                .font(Em.edge)
                                .foregroundStyle(model.selfTimer > 0 ? Em.onAmber : Em.ink)
                        }
                        .padding(.horizontal, Em.space3)
                        .frame(minHeight: 36)
                        .background(model.selfTimer > 0 ? Em.amber : Em.surface, in: .capsule)
                        .overlay(Capsule().strokeBorder(model.selfTimer > 0 ? Em.amber : Em.line, lineWidth: 1))
                    }
                    .buttonStyle(TactileScaleStyle())
                    .accessibilityLabel("Self timer, \(model.selfTimer > 0 ? "\(model.selfTimer) seconds" : "off")")

                    if model.subjectViewAvailable {
                        EmCircleButton(
                            symbol: "rectangle.portrait.on.rectangle.portrait",
                            label: "Subject view on outer display",
                            active: model.subjectView,
                            size: 36,
                            hitSize: 36
                        ) {
                            model.subjectView.toggle()
                        }
                    }
                }
                portraitShutterRow(compact: true)
                EmTabBar(selection: $tab)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, Em.space4)
            .padding(.vertical, Em.space2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.easeOut(duration: 0.2), value: dial)
    }

    /// Inner display open like a book (vertical fold down the middle):
    /// Leading page holds the top utility bar, full-height optical viewfinder, and telemetry strip;
    /// the hinge crease stays empty; trailing page holds the unified control deck.
    private func sideBySidePages(division d: CGRect, size: CGSize) -> some View {
        let trailingWidth = max(size.width - d.maxX, 0)
        return HStack(spacing: 0) {
            VStack(spacing: Em.space2) {
                portraitTopBar(compact: true)
                viewfinder()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { statusOverlay }
                telemetryStrip
            }
            .padding(.horizontal, Em.space4)
            .padding(.vertical, Em.space3)
            .frame(width: d.minX)

            Em.line.opacity(0.6).frame(width: max(d.width, 1))

            column("deck", width: trailingWidth) {
                wideControlDeck
            }
        }
        .animation(.easeOut(duration: 0.22), value: dial)
    }

    /// Inner display unfolded flat (landscape):
    /// Left optical canvas (top utility bar, full-height viewfinder, telemetry strip) paired with
    /// the redesigned right-hand control deck (tab bar, Film Bag or EV/ISO/SS dial card, lens & EV
    /// row, and tactile shutter deck) — all kept clear of any active camera occlusion regions.
    private func wideLayout(size: CGSize) -> some View {
        let deckWidth = min(356, max(288, size.width * 0.36))
        return HStack(spacing: Em.space4) {
            VStack(spacing: Em.space2) {
                portraitTopBar(compact: false)
                viewfinder()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { statusOverlay }
                telemetryStrip
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            column("deck", width: deckWidth) {
                wideControlDeck
            }
        }
        .padding(.horizontal, Em.space4)
        .padding(.vertical, Em.space3)
        .animation(.easeOut(duration: 0.22), value: dial)
    }

    /// Redesigned right-hand control deck for unfolded flat and book-fold iPhone Duo layouts.
    private var wideControlDeck: some View {
        VStack(spacing: Em.space3) {
            EmTabBar(selection: $tab)

            if let dial {
                portraitDialDrawer(dial)
                    .transition(.opacity)
                Spacer(minLength: 0)
            } else {
                wideFilmBagCard
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
            }

            wideSecondaryRow
            portraitShutterRow(compact: false)
        }
        .padding(.horizontal, Em.space3)
        .padding(.vertical, Em.space3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Em.surfaceLow, in: .rect(cornerRadius: Em.radiusLg))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusLg).strokeBorder(Em.line, lineWidth: 1))
    }

    /// Vertical Film Bag card for unfolded/book Duo layouts: live GPU swatches for all 5 bag rolls
    /// in the same dark surface + warm hairline + amber active style as the Film Shelf.
    private var wideFilmBagCard: some View {
        VStack(alignment: .leading, spacing: Em.space2) {
            HStack {
                HStack(spacing: Em.space1) {
                    Image(systemName: "film")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Em.amber)
                    Text("BAG \(model.bag.count)/5").emEdge(Em.inkMuted)
                }
                Spacer()
                Button { tab = .shelf } label: {
                    HStack(spacing: 3) {
                        Text("All \(model.catalogue?.stocks.count ?? 72)")
                            .font(Em.labelSm.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Em.amber)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("All films, opens the shelf")
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: Em.space2) {
                        ForEach(Array(model.bag.enumerated()), id: \.element.id) { index, stock in
                            wideFilmRow(stock, index: index)
                        }
                    }
                }
                .onChange(of: model.stock?.id, initial: true) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(Em.space3)
        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
    }

    @ViewBuilder
    private func wideFilmRow(_ stock: Stock, index: Int) -> some View {
        let on = index == model.stockIndex
        let rowContent = HStack(spacing: Em.space2) {
            swatch(stock)
                .frame(width: 52, height: 38)
                .clipShape(.rect(cornerRadius: Em.radiusSm))
                .overlay(alignment: .topTrailing) {
                    if stock.isSpectral { SpectralMark(iconOnly: true).padding(2) }
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(stock.shortName)
                    .font(Em.label)
                    .foregroundStyle(on ? Em.amber : Em.ink)
                    .lineLimit(1)
                Text(stock.tagline ?? stock.subtitle)
                    .font(Em.labelSm)
                    .foregroundStyle(Em.inkMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: Em.space1)
            if on {
                Text("Loaded")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .textCase(.uppercase)
                    .foregroundStyle(Em.onAmber)
                    .padding(.horizontal, Em.space2)
                    .padding(.vertical, 3)
                    .background(Em.amber, in: .capsule)
            }
        }
        .padding(Em.space2)
        .background(on ? Em.surfaceRaised : Em.surfaceLow, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: Em.radiusMd)
                .strokeBorder(on ? (model.isComparing ? Em.shutterWhite : Em.amber) : Em.line.opacity(0.75), lineWidth: on ? 1.5 : 1)
        )
        .contentShape(.rect(cornerRadius: Em.radiusMd))

        if on {
            rowContent
                .id(stock.id)
                .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(stock.name)\(stock.isSpectral ? ", spectral" : ""), loaded")
                .accessibilityHint("Touch and hold to see the scene without film")
                .accessibilityAddTraits(.isSelected)
        } else {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { model.stockIndex = index }
            } label: {
                rowContent
            }
            .buttonStyle(TactileScaleStyle())
            .id(stock.id)
            .accessibilityLabel("Load \(stock.name)\(stock.isSpectral ? ", spectral" : "")")
        }
    }

    /// Lens switcher + EV trigger row for the unfolded control deck.
    private var wideSecondaryRow: some View {
        let lenses = model.info?.lenses ?? [.wide]
        return HStack(spacing: Em.space2) {
            if lenses.count > 1 && !model.isFront {
                HStack(spacing: Em.space1) {
                    ForEach(lenses, id: \.self) { lens in
                        let on = lens == model.info?.lens
                        Button { Task { await model.setLens(lens) } } label: {
                            Text(on ? lens.rawValue : lens.rawValue.replacingOccurrences(of: "×", with: ""))
                                .font(Em.edge)
                                .foregroundStyle(on ? Em.amber : Em.inkMuted)
                                .padding(.horizontal, Em.space2)
                                .frame(minWidth: 36, minHeight: 34)
                                .background(on ? Em.surfaceHighest : Color.clear, in: .capsule)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isFlipping)
                        .accessibilityLabel(lens == .wide ? "Main camera" : "Ultra wide")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(Em.surface, in: .capsule)
                .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
                .sensoryFeedback(.selection, trigger: model.info?.lens)
            }

            Spacer(minLength: Em.space1)

            Button {
                guard !model.isManual else {
                    openManualDial(.iso)
                    return
                }
                withAnimation(.easeOut(duration: 0.18)) {
                    dial = dial == .bias ? nil : .bias
                }
            } label: {
                HStack(spacing: Em.space1) {
                    Image(systemName: "plusminus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Em.amber)
                    Text(model.isManual ? "M \(meterText)" : "\(biasText) EV")
                        .font(Em.edge)
                        .foregroundStyle(dial == .bias ? Em.amber : Em.ink)
                }
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 36)
                .background(Em.surface, in: .capsule)
                .overlay(Capsule().strokeBorder(dial == .bias ? Em.amber : Em.line, lineWidth: 1))
            }
            .buttonStyle(TactileScaleStyle())
            .accessibilityLabel(model.isManual ? "Meter \(meterText)" : "Exposure \(evText)")
        }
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

    /// - Parameter chrome: the settings along the top edge and the lenses along the lower one
    ///   (a phone's layout; the others have them beside the picture).
    /// - Parameter bottomInset: how much of the picture's lower edge the controls cover; its
    ///   lenses move up above them.
    private func viewfinder(chrome: Bool = false, bottomInset: CGFloat = 0) -> some View {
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
            // The shutter flash: crisp 90 ms white flash feedback as each frame is taken.
            Em.shutterWhite
                .keyframeAnimator(initialValue: 0.0, trigger: model.shutterBlinks) { view, opacity in
                    view.opacity(opacity)
                } keyframes: { _ in
                    LinearKeyframe(0.65, duration: 0.03)
                    LinearKeyframe(0.0, duration: 0.09)
                }
                .allowsHitTesting(false)
            if model.showGrid {
                DashedThirds()
            }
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
            .padding(.bottom, max(bottomInset, clear.bottom))

            if let n = model.countdown {
                Text("\(n)").font(.system(size: 120, weight: .bold, design: .rounded)).shadow(radius: 10)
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
        .clipShape(.rect(cornerRadius: Em.radiusLg))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusLg).strokeBorder(Em.line, lineWidth: 1))
        .animation(.easeOut(duration: 0.2), value: model.isLocked)
        .animation(.snappy(duration: 0.25), value: model.effectiveAspect)
        .accessibilityHint("Tap to focus; touch and hold to lock focus and exposure; swipe to change roll")
    }

    private var viewfinderTouches: some View {
        ViewfinderTouchSurface(
            onTap: { point, size in
                if dial != nil || showingFilmDrawer {
                    withAnimation(.easeOut(duration: 0.16)) { dial = nil; showingFilmDrawer = false }
                }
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

    /// Tap to switch RAW format; touch and hold for the debug overlay.
    private var rawBadge: some View {
        let canSwitch = !model.isFront && model.availableKinds.count > 1
        return Text(model.isFront ? "HEIF" : (model.rawKind == .proRAW ? "ProRAW" : "RAW"))
            .emEdge(canSwitch ? Em.ink : Em.inkMuted)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Em.scrim, in: .capsule)
            .frame(minHeight: Em.tapMin)
            .contentShape(.rect)
            .onTapGesture { if canSwitch { switchRawKind() } }
            .onLongPressGesture { showingDebug.toggle() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.isFront ? "HEIF" : (model.rawKind == .proRAW ? "Apple ProRAW" : "Bayer RAW"))
            .accessibilityHint(canSwitch ? "Switch RAW format" : "")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if canSwitch { switchRawKind() } }
    }

    private func switchRawKind() {
        let kinds = model.availableKinds
        if let i = kinds.firstIndex(of: model.rawKind) { model.rawKind = kinds[(i + 1) % kinds.count] }
    }

    /// Errors, and the M2 debug overlay (long-press the frame counter).
    @ViewBuilder private var statusLine: some View {
        if case .failed(let message) = model.status {
            Text(message).font(Em.callout).foregroundStyle(Em.danger).multilineTextAlignment(.center)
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
                            withAnimation(.snappy) { model.load(stock) }
                            model.clearSuggestions()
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
        EmShutter(busy: model.isCapturing || model.countdown != nil, hapticsEnabled: model.shutterHaptics) {
            Task { await model.shutterPressed() }
        }
        .disabled(!(model.info.map { $0.isFront || $0.availableKinds.contains(model.rawKind) } ?? false))
    }

    // MARK: Exposure & Dial Helpers

    /// ISO or shutter: switches to manual (from what the camera is doing now) and opens its dial;
    /// a second tap closes it.
    private func openManualDial(_ which: Dial) {
        withAnimation(.easeOut(duration: 0.2)) {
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

    private var biasText: String {
        abs(model.exposureBias) < 0.05 ? "0.0" : String(format: "%+.1f", model.exposureBias).replacingOccurrences(of: "-", with: "−")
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

    /// The fold, styled as a passive camera top-plate LCD strip (live ISO, shutter speed, stock).
    private var creaseLabel: some View {
        HStack(spacing: Em.space3) {
            Text(model.waistLevel ? "6×6 · \(Int((model.hingeAngle * 180 / .pi).rounded()))°" : "HINGE \(Int((model.hingeAngle * 180 / .pi).rounded()))°")
                .emEdge(Em.amber)
            Text("ISO \(isoText) · SS \(shutterValueText)")
                .emEdge(Em.inkMuted)
            Text(model.stock?.shortName ?? "Film")
                .emEdge(Em.ink)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Em.surfaceLow)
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
