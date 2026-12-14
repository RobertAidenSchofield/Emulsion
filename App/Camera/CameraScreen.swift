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

    /// Portrait phone layout: top utility bar, optical viewfinder with quiet telemetry strip below,
    /// progressive-disclosure EV/Film drawers, thumb-zone control deck, and unified bottom tab pill.
    /// Wider than tall (iPhone Duo open flat, landscape): the wide layout.
    @ViewBuilder private func singleDisplay(size: CGSize) -> some View {
        if size.width > size.height {
            wideLayout(size: size)
        } else {
            VStack(spacing: Em.space3) {
                portraitTopBar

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
                    portraitShutterRow
                    EmTabBar(selection: $tab)
                }
            }
            .padding(.horizontal, Em.space4)
            .padding(.vertical, Em.space2)
            .animation(.easeOut(duration: 0.22), value: dial)
            .animation(.easeOut(duration: 0.22), value: showingFilmDrawer)
        }
    }

    /// Top utility bar above the viewfinder: Settings · Aspect · Flash on left; RAW · AUTO/MANUAL on right.
    private var portraitTopBar: some View {
        HStack(spacing: Em.space2) {
            HStack(spacing: Em.space2) {
                EmCircleButton(symbol: "slider.horizontal.3", label: "Camera settings") {
                    showingSettings = true
                }
                EmUtilityChip(title: model.effectiveAspect.rawValue, mono: true) {
                    withAnimation(.easeOut(duration: 0.16)) { model.cycleAspect() }
                }
                .disabled(model.waistLevel)
                .accessibilityLabel("Aspect ratio \(model.effectiveAspect.rawValue)")

                EmCircleButton(
                    symbol: model.flash.symbol,
                    label: "Flash \(model.flash.rawValue)",
                    active: model.flash != .off
                ) {
                    model.cycleFlash()
                }
            }

            Spacer(minLength: Em.space2)

            HStack(spacing: Em.space2) {
                let canSwitchRaw = !model.isFront && model.availableKinds.count > 1
                Text(model.isFront ? "HEIF" : (model.rawKind == .proRAW ? "ProRAW" : "RAW"))
                    .font(Em.edge)
                    .foregroundStyle(canSwitchRaw ? Em.ink : Em.inkMuted)
                    .padding(.horizontal, Em.space3)
                    .frame(minHeight: 32)
                    .background(Em.surfaceRaised, in: .capsule)
                    .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
                    .frame(minHeight: Em.tapMin)
                    .contentShape(.capsule)
                    .onTapGesture { if canSwitchRaw { switchRawKind() } }
                    .onLongPressGesture { showingDebug.toggle() }
                    .accessibilityLabel(model.isFront ? "HEIF" : (model.rawKind == .proRAW ? "Apple ProRAW" : "Bayer RAW"))
                    .accessibilityAddTraits(.isButton)

                EmUtilityChip(
                    title: model.isManual ? "MANUAL" : "AUTO",
                    mono: true,
                    filled: true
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
                                .frame(minWidth: 32, minHeight: 30)
                                .background(on ? Em.surfaceHighest : .clear, in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(lens == .wide ? "Main camera" : "Ultra wide")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(Em.space1)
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
    private var portraitShutterRow: some View {
        HStack {
            portraitRollPreview
                .frame(maxWidth: .infinity, alignment: .leading)
            shutter
            EmCircleButton(
                symbol: "arrow.triangle.2.circlepath",
                label: model.isFront ? "Switch to main camera" : "Switch to front camera",
                size: 48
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

    private var portraitRollPreview: some View {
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
                .frame(width: 48, height: 48)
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
                if chrome {
                    settingsGroup(.horizontal)
                        .padding(.horizontal, Em.space1)
                        .background(Em.scrim, in: .rect(cornerRadius: Em.radiusMd))
                        .padding(.leading, clear.topLeading)
                        .padding(.trailing, clear.topTrailing)
                }
                if model.isLocked {
                    LockBanner().transition(.opacity)
                }
                Spacer()
                if model.rearFacesUser {
                    HStack { Spacer(); Text("Selfie").emEdge(Em.ink).padding(6).background(Em.scrim, in: .capsule) }
                }
                if chrome {
                    lensGroup(.horizontal)
                        .padding(.leading, clear.bottomLeading)
                        .padding(.trailing, clear.bottomTrailing)
                }
            }
            .padding(.horizontal, chrome ? Em.space3 : Em.space4)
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

    private var rollButton: some View {
        Button { tab = .roll } label: {
            Group {
                if let image = lastThumbnail { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                else { Em.surfaceRaised }
            }
            .frame(width: 52, height: 52)
            .clipShape(.rect(cornerRadius: Em.radiusSm))
            .overlay(RoundedRectangle(cornerRadius: Em.radiusSm).strokeBorder(Em.lineStrong, lineWidth: 1))
            .overlay { if model.developing > 0 { ProgressView().tint(Em.ink) } }
        }
        .accessibilityLabel("Roll")
        .accessibilityValue(model.developing > 0 ? "Developing" : "")
    }

    // MARK: Control groups (every layout)

    /// MENU, the picture's shape, AUTO / MANUAL, ISO and shutter speed: spaced down a column, or
    /// across the top of a phone's picture (`.horizontal`: smaller, on a scrim).
    private func settingsGroup(_ axis: Axis) -> some View {
        let compact = axis == .horizontal
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            Spacer(minLength: 0)
            settingsMenu(compact: compact)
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
            .accessibilityHint("Set the ISO by hand")
            Spacer(minLength: 0)
            Button { openManualDial(.shutter) } label: {
                SideReadout(title: "SS", value: shutterValueText, active: dial == .shutter, dimmed: model.readout == nil, compact: compact)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shutter speed \(shutterValueText)")
            .accessibilityHint("Set the shutter speed by hand")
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

    /// Opens the elevated Camera Settings sheet (used by Duo/wide layouts).
    private func settingsMenu(compact: Bool) -> some View {
        Button { showingSettings = true } label: {
            Text("MENU")
                .font(.system(size: compact ? 15 : 17, weight: .medium).width(.condensed))
                .tracking(1)
                .foregroundStyle(Em.amber)
                .frame(minWidth: compact ? 52 : 72, minHeight: Em.tapMin)
                .contentShape(.rect)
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
                .frame(width: onPicture ? 40 : 48, height: onPicture ? Em.tapMin : 48)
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
                .id(stock.id)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(stock.name)\(stock.isSpectral ? ", spectral" : ""), loaded")
                .accessibilityHint("Touch and hold to see the scene without film")
                .accessibilityAddTraits(.isSelected)
        } else {
            Button { withAnimation(.snappy) { model.stockIndex = index } } label: { tile }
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
                        Text("METER").font(.system(size: compact ? 9 : 10, weight: .semibold).width(.condensed)).tracking(1)
                    }
                }
                .foregroundStyle(dial == .bias ? Em.onAmber : Em.amber)
                .frame(maxWidth: .infinity, minHeight: compact ? Em.tapMin : 60)
                .background(dial == .bias ? Em.amber : .clear)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isManual ? "Meter, \(meterText) stops" : "Exposure compensation, \(evText)")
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
                Text("\(c.next)/\(c.capacity)").emEdge(Em.ink)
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
        .frame(height: 38)
        .background(.white)
        .clipShape(.capsule)
        .overlay(Capsule().strokeBorder(model.isComparing ? Em.amber : .clear, lineWidth: 2))
        .contentShape(.capsule)
        .onTapGesture { withAnimation(.snappy(duration: 0.25)) { dial = nil } }
        .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Film, \(model.stock?.name ?? "none")")
        .accessibilityHint("Touch and hold to see the scene without film")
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
