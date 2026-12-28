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
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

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
                .ignoresSafeArea(.container, edges: .horizontal)
                .accessibilityHidden(tab != .camera)
                .allowsHitTesting(tab == .camera)

            if tab != .camera {
                VStack(spacing: 0) {
                    if !hidesNavigation && toolbarVerticalEdge == nil { CollectionHeader(selection: $tab) }
                    if tab == .shelf, let catalogue = model.catalogue, let previews = shelfPreviews {
                        ShelfView(catalogue: catalogue, bagIDs: model.bagIDs, current: model.stock?.id,
                                  previews: previews, live: liveTiles, embedded: true,
                                  onOpenCamera: { tab = .camera },
                                  onAddToBag: { model.addToBag($0, replacing: $1); tab = .camera },
                                  onChoose: choose)
                    } else if tab == .roll {
                        RollView(model: model, embedded: true, openCamera: { tab = .camera },
                                 onSwitchCollection: { tab = .library })
                    } else if tab == .library {
                        LibraryView(model: model, openCamera: { tab = .camera },
                                    onSwitchCollection: { tab = .roll })
                    }
                }
                .background(Color.black.ignoresSafeArea())
                .environment(\.colorScheme, .dark)
                .onPreferenceChange(HidesCollectionHeaderKey.self) { hidesNavigation = $0 }
                .transition(.opacity)
            }
        }
        .toolbarVerticalBehavior(tab == .camera ? .disabled : .automatic)
        .statusBarHidden(tab == .camera)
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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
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
    /// Active manual dial (ISO or shutter), nil when collapsed.
    /// `-EmulsionDial iso` (launch argument) starts with one open: screenshots and UI checks.
    @State private var dial = Dial(rawValue: UserDefaults.standard.string(forKey: "EmulsionDial") ?? "")

    enum Dial: String { case iso, shutter }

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
        // On iPhone Duo, `toolbarVerticalBehavior(.disabled)` gives the camera the full display
        // width (466×678 outer, 951×669 inner). On the outer screen, controls move into an 84 pt
        // hardware-edge rail so the 4:3 viewfinder fills the full 382 pt canvas without letterboxing.
        GeometryReader { geo in
            let main = geo.size
            let division = geo.reservedRegions(kind: .division).first(where: { $0.isActive && ($0.frame.width > 0 || $0.frame.height > 0) })?.frame
            let cameras = geo.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
            let isWide = horizontalSizeClass == .regular || main.width > main.height
            let fakeStrip = CGFloat(UserDefaults.standard.double(forKey: "EmulsionSideStrip"))
            let railEdge: HorizontalEdge? = toolbarVerticalEdge ?? (fakeStrip >= 56 ? .trailing : nil)
            let railWidth: CGFloat = railEdge != nil ? max(fakeStrip, 84) : 0
            let useOuterRail = division == nil && !isWide && railEdge != nil && (main.width - railWidth) >= 280
            // On the inner display nothing may sit under the under-display camera while it's on:
            // the pages start below it. (Outer portrait display clears it directly in the rail or bar.)
            let pagesTop = (division == nil && !isWide) ? 0 : min(cameras.filter { $0.minY < 80 && $0.minX < main.width && $0.height < 120 }.map(\.maxY).max() ?? 0, 80)
            Group {
                if let d = division, d.width > d.height {
                    stackedPages(division: d, size: main)        // inner display, fold across (tabletop / waist-level)
                } else if let d = division {
                    sideBySidePages(division: d, size: main)     // inner display, fold down the middle (book)
                } else if isWide {
                    wideLayout(size: main)                       // inner display open flat
                } else if useOuterRail, let edge = railEdge {
                    outerDuoPortrait(size: main, railEdge: edge, railWidth: railWidth, occlusions: cameras)
                } else {
                    compactPortrait(size: main)                  // standard iPhones, narrow Split View
                }
            }
            .padding(.top, pagesTop)
            .frame(width: main.width, height: main.height)
            .coordinateSpace(.named(Self.space))
            .onChange(of: cameras, initial: true) { _, new in occlusions = new }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(Em.ink)
        .onChange(of: phase == .active && tab == .camera, initial: true) { _, visible in
            if !visible { compareWhileHeld(false) }
            model.setCameraVisible(visible)
        }
        .onDisappear { compareWhileHeld(false); model.setCameraVisible(false) }
        .onChange(of: model.isManual) { _, isManual in if !isManual { dial = nil } }
        .background(HingeReader { model.hingeChanged($0, angle: $1) })
        // Keep `_AVKit_SwiftUI`'s UIView wrapper in `.background` so it never clips touches in the outer rail.
        .background {
            Color.clear
                .onCameraCaptureEvent(isEnabled: tab == .camera && model.volumeShutter) { event in
                    if event.phase == .ended { Task { await model.shutterPressed() } }
                }
        }
        .sensoryFeedback(.selection, trigger: model.stock?.id)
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

    private var cameraViewfinder: some View {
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
    }

    private var shutterRow: some View {
        HStack {
            rollButton.frame(width: 60)
            Spacer()
            shutter
            Spacer()
            flipButton(onPicture: false).frame(width: 60)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 22)
        .frame(minHeight: 82, maxHeight: 92)
        .background(Color.black)
    }

    /// iPhone Duo outer screen (466×678 pt): full-width 382 pt viewfinder + EV/film strip on
    /// the main canvas, and an 84 pt hardware-edge rail holding utility controls above and the
    /// shutter/roll/flip thumb cluster below (clear of the outer front camera occlusion).
    private func outerDuoPortrait(size: CGSize, railEdge: HorizontalEdge, railWidth: CGFloat, occlusions: [CGRect]) -> some View {
        let railMinX: CGFloat = railEdge == .leading ? 0 : size.width - railWidth
        let railRect = CGRect(x: railMinX, y: 0, width: railWidth, height: size.height)
        let hits = occlusions.map { $0.intersection(railRect) }.filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        let topClear = max(hits.filter { $0.midY < size.height / 2 }.map(\.maxY).max() ?? 0, 54)
        let bottomClear = max(hits.filter { $0.midY >= size.height / 2 }.map { size.height - $0.minY }.max() ?? 0, 14)

        let canvas = VStack(spacing: 0) {
            cameraViewfinder
            Group {
                if filmsOpen {
                    quickFilms(closable: true).transition(.opacity)
                } else {
                    VStack(spacing: 0) { shootingControls(showFilmToggle: true) }
                }
            }
            .frame(height: min(124, max(100, size.height * 0.165)))
            .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        let rail = VStack(spacing: 0) {
            VStack(spacing: 4) {
                settingsMenu()
                    .overlay(alignment: .topTrailing) {
                        if model.selfTimer > 0 {
                            Text("\(model.selfTimer)s").font(.caption2.bold()).foregroundStyle(Em.amber)
                                .offset(x: 4, y: -2).allowsHitTesting(false)
                        }
                    }
                flashButton(onPicture: false)
                rawBadge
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
            }

            Spacer(minLength: Em.space2)

            VStack(spacing: 14) {
                flipButton(onPicture: false)
                EmShutter(busy: model.isCapturing, cancel: model.countdown != nil, haptics: model.shutterHaptics, diameter: 68) {
                    Task { await model.shutterPressed() }
                }
                .disabled(model.countdown == nil && !model.canShoot)
                rollButton
            }
        }
        .buttonStyle(.plain)
        .padding(.top, topClear)
        .padding(.bottom, bottomClear)
        .frame(width: railWidth, height: size.height)
        .background(Color.black)

        return HStack(spacing: 0) {
            if railEdge == .leading {
                rail
                Em.line.opacity(0.35).frame(width: 1)
                canvas
            } else {
                canvas
                Em.line.opacity(0.35).frame(width: 1)
                rail
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: tab) { _, new in if new == .camera { filmsOpen = false } }
        .onChange(of: filmsOpen) { _, shown in if shown { dial = nil } }
    }

    /// Compact portrait: standard iPhones and narrow Split View.
    private func compactPortrait(size: CGSize) -> some View {
        VStack(spacing: 0) {
            cameraBar(includeOcclusionTop: true)
            cameraViewfinder
            // Share one fixed control area to preserve the viewfinder framing (compresses for PiP).
            Group {
                if filmsOpen {
                    quickFilms(closable: true).transition(.opacity)
                } else {
                    VStack(spacing: 0) { shootingControls(showFilmToggle: true) }
                }
            }
            .frame(height: min(124, max(96, size.height * 0.15)))
            shutterRow
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: tab) { _, new in if new == .camera { filmsOpen = false } }
        .onChange(of: filmsOpen) { _, shown in if shown { dial = nil } }
    }

    /// Unified Hybrid control deck for the inner display (open flat and book-folded).
    /// Keeps the exact same hierarchy and controls as closed, while surfacing the live film
    /// carousel inline alongside exposure and shutter.
    private func hybridControlDeck(height: CGFloat) -> some View {
        let filmHeight = min(132, max(108, height * 0.2))
        return VStack(spacing: 0) {
            cameraBar(includeOcclusionTop: false)
            Spacer(minLength: Em.space3)
            quickFilms(closable: false)
                .frame(height: filmHeight)
            Spacer(minLength: Em.space3)
            VStack(spacing: 0) {
                shootingControls(showFilmToggle: false)
            }
            Spacer(minLength: Em.space3)
            shutterRow
        }
        .padding(.vertical, Em.space2)
        .background(Color.black)
    }

    private func cameraBar(includeOcclusionTop: Bool) -> some View {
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
        .padding(.top, includeOcclusionTop ? min(64, max(0, occlusions.filter { $0.minY < 44 }.map(\.maxY).max() ?? 0)) : 0)
        .overlay(alignment: .topTrailing) {
            if model.selfTimer > 0 {
                Text("\(model.selfTimer)s").font(.caption2.bold()).foregroundStyle(Em.amber)
                    .padding(.trailing, 6).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private func shootingControls(showFilmToggle: Bool) -> some View {
        if model.isManual || dial == .iso || dial == .shutter {
            HStack(spacing: 0) {
                Button("ISO \(isoText)") { openManualDial(.iso) }
                    .foregroundStyle(dial == .iso ? Em.amber : Em.ink).frame(minHeight: 44)
                Spacer()
                Text("M \(meterText)").foregroundStyle(Em.inkMuted)
                Spacer()
                Button(shutterValueText) { openManualDial(.shutter) }
                    .foregroundStyle(dial == .shutter ? Em.amber : Em.ink).frame(minWidth: 44, minHeight: 44)
                if showFilmToggle {
                    Spacer()
                    Button { toggleFilms(true) } label: { Image(systemName: "film").frame(width: 44, height: 44) }
                        .accessibilityLabel("Choose film")
                }
            }
            .font(.subheadline.monospacedDigit()).padding(.horizontal, 18)
            if let dial {
                self.dial(for: dial, axis: .horizontal).frame(height: 50).padding(.horizontal, 20)
            } else if showFilmToggle {
                filmSelector
            }
        } else {
            AdjustmentScale(value: Double(model.exposureBias), limit: 2, step: 0.1,
                            label: "Exposure compensation", readout: evText, fixed: true) {
                model.exposureBias = Float($0)
            }
            .padding(.horizontal, 20)
            if showFilmToggle { filmSelector }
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

    private func quickFilms(closable: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { tab = .shelf } label: {
                    Image(systemName: "square.grid.2x2").frame(width: 60, height: 44)
                }
                .accessibilityLabel("All films")
                if closable {
                    Button { toggleFilms(false) } label: {
                        HStack(spacing: 6) {
                            Text(model.stock?.shortName ?? "Films").font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                    }
                    .accessibilityHint("Close film strip")
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "film").foregroundStyle(Em.amber).font(.subheadline)
                        Text(model.stock?.shortName ?? "Films").font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(.rect)
                    .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: compareWhileHeld)
                    .accessibilityLabel("Film, \(model.stock?.name ?? "none")")
                    .accessibilityAction(named: model.isComparing ? "Restore film" : "Show unfiltered") { model.isComparing.toggle() }
                }
                let position = model.bag.isEmpty ? 0 : model.stockIndex + 1
                Text(String(format: "%02d/%02d", position, model.bag.count))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(Em.inkMuted).frame(width: 60)
                    .accessibilityLabel("Film \(position) of \(model.bag.count)")
            }
            GeometryReader { geo in
                let width = max(76, min(108, geo.size.width / 3.4))
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 9) {
                            ForEach(model.bag) { film in
                                let active = film.id == model.stock?.id
                                Button {
                                    if active && carouselID == film.id {
                                        if closable { toggleFilms(false) }
                                    } else {
                                        withAnimation(.snappy) { centerFilm(film.id) }
                                    }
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
                    .contentMargins(.horizontal, max(0, (geo.size.width - width) / 2), for: .scrollContent)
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
            if closable, drag.translation.height > max(25, abs(drag.translation.width)) { toggleFilms(false) }
        })
        .accessibilityAction(.escape) { if closable { toggleFilms(false) } }
    }

    /// Tabletop / waist-level (horizontal fold): square viewfinder on the upper screen,
    /// subtle crease hairline, and all Hybrid controls on the stable lower half.
    private func stackedPages(division d: CGRect, size: CGSize) -> some View {
        let baseHeight = max(size.height - d.maxY, 0)
        return VStack(spacing: 0) {
            cameraViewfinder
                .padding(.horizontal, Em.space4)
                .padding(.vertical, Em.space2)
                .frame(height: d.minY)

            creaseLabel.frame(height: max(d.height, 24))

            VStack(spacing: 0) {
                cameraBar(includeOcclusionTop: false)
                Spacer(minLength: 0)
                Group {
                    if filmsOpen {
                        quickFilms(closable: true).transition(.opacity)
                    } else {
                        VStack(spacing: 0) { shootingControls(showFilmToggle: true) }
                    }
                }
                .frame(height: min(124, max(96, baseHeight * 0.36)))
                Spacer(minLength: 0)
                shutterRow
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .animation(.snappy(duration: 0.25), value: dial)
    }

    /// Book-folded (vertical fold): viewfinder on the leading page, Hybrid control deck on the trailing page.
    private func sideBySidePages(division d: CGRect, size: CGSize) -> some View {
        let pageWidth = max(size.width - d.maxX, 0)
        return HStack(spacing: 0) {
            cameraViewfinder
                .padding(Em.space2)
                .frame(width: d.minX)

            Color.clear.frame(width: d.width)

            hybridControlDeck(height: size.height)
                .frame(width: pageWidth)
        }
        .background(Color.black)
        .animation(.snappy(duration: 0.25), value: dial)
    }

    /// Open flat (regular width): viewfinder fills the leading canvas, Hybrid control deck on the trailing side.
    private func wideLayout(size: CGSize) -> some View {
        let deckWidth = min(max(size.width * 0.38, 300), 420)
        return HStack(spacing: 0) {
            cameraViewfinder
                .padding(Em.space3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Em.line.opacity(0.45).frame(width: 1)

            hybridControlDeck(height: size.height)
                .frame(width: deckWidth)
        }
        .background(Color.black)
        .animation(.snappy(duration: 0.25), value: dial)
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

    // MARK: Control helpers (shared across poses)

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

    @ViewBuilder private func dial(for which: Dial, axis: Axis) -> some View {
        switch which {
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

    /// The fold, labelled with the hinge angle (and waist-level when it's half open).
    private var creaseLabel: some View {
        Text(model.waistLevel
             ? "Waist-level · hinge \(Int((model.hingeAngle * 180 / .pi).rounded()))°"
             : "Hinge \(Int((model.hingeAngle * 180 / .pi).rounded()))°")
            .emEdge(Em.inkMuted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .overlay(alignment: .top) { Em.line.opacity(0.45).frame(height: 1) }
            .overlay(alignment: .bottom) { Em.line.opacity(0.45).frame(height: 1) }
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
