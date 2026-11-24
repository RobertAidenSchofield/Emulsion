import SwiftUI

struct CameraScreen: View {
    @State private var model = CameraModel()
    @State private var showingShelf = false
    @State private var shelfPreviews: ShelfPreviews?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let renderer = model.renderer {
                MetalViewfinder(
                    renderer: renderer,
                    deviceID: model.info?.deviceID,
                    isWideColor: model.info?.activeColorSpace != .sRGB,
                    onCaptureAngle: { model.captureRotationAngle = $0 }
                )
                .ignoresSafeArea()
                // Swipe left/right across the viewfinder to change roll.
                .gesture(
                    DragGesture(minimumDistance: 30)
                        .onEnded { drag in
                            let dx = drag.translation.width, dy = drag.translation.height
                            guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                            withAnimation(.snappy) { model.selectStock(offset: dx < 0 ? 1 : -1) }
                        }
                )
            }

            VStack {
                topBar
                Spacer()
                if case .failed(let message) = model.status {
                    Text(message)
                        .font(.footnote)
                        .padding(10)
                        .background(.red.opacity(0.8), in: .rect(cornerRadius: 8))
                }
                rollStrip
                bottomBar
            }
            .padding()
            .foregroundStyle(.white)
        }
        .sensoryFeedback(.selection, trigger: model.stock?.id)
        .sheet(isPresented: $showingShelf) {
            if let catalogue = model.catalogue, let previews = shelfPreviews {
                ShelfView(catalogue: catalogue, bagIDs: model.bagIDs, current: model.stock?.id,
                          previews: previews) { stock in
                    withAnimation(.snappy) { model.load(stock) }
                    showingShelf = false
                }
            }
        }
        .task {
            shelfPreviews = ShelfPreviews(renderer: model.renderer)
            await model.start()
        }
    }

    private var topBar: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                if model.info != nil {
                    rawPicker
                }
                // Who sets the film JPEG's brightness: the iPhone's exposure, or a lab-style re-meter.
                Button("Meter: \(model.autoExposure ? "Lab" : "iPhone")") { model.autoExposure.toggle() }
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.5), in: .capsule)
                    .accessibilityHint("Lab re-meters each photo to mid-grey like a film lab; iPhone keeps the camera's exposure")
                if let last = model.lastCapture {
                    Text("Last: \(last.kind.rawValue) \(Int(last.dimensions.width))×\(Int(last.dimensions.height))")
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.5), in: .capsule)
                }
                if model.developing > 0 {
                    Text("Developing \(model.developing)…")
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.5), in: .capsule)
                } else if let dev = model.lastDevelop {
                    Text((dev.autoExposureEV == 0
                          ? String(format: "Dev %.1fs", dev.seconds)
                          : String(format: "Dev %.1fs · Lab %+.1f EV", dev.seconds, dev.autoExposureEV))
                         + " · \(dev.engine)")
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.5), in: .capsule)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Text("\(model.shotCount)")
                    .font(.caption.monospaced())
                if let renderer = model.renderer, let info = model.info {
                    ViewfinderStatsView(renderer: renderer, info: info,
                                        startup: model.startup, launchTime: model.launchTime)
                }
            }
        }
    }

    /// ProRAW / RAW (Bayer) toggle. A pipeline this camera lacks is shown dimmed.
    private var rawPicker: some View {
        HStack(spacing: 2) {
            ForEach(RawKind.allCases, id: \.self) { kind in
                let available = model.availableKinds.contains(kind)
                Button(kind.rawValue) { model.rawKind = kind }
                    .font(.caption.monospaced().weight(model.rawKind == kind ? .bold : .regular))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(model.rawKind == kind ? .white.opacity(0.25) : .clear, in: .capsule)
                    .opacity(available ? 1 : 0.35)
                    .disabled(!available || model.isCapturing)
                    .accessibilityLabel(kind == .bayer ? "Bayer RAW" : "Apple ProRAW")
                    .accessibilityAddTraits(model.rawKind == kind ? .isSelected : [])
            }
        }
        .padding(2)
        .background(.black.opacity(0.5), in: .capsule)
    }

    /// The five rolls in the bag as live tiles (tap to load) and the way to the shelf.
    private var rollStrip: some View {
        VStack(spacing: 4) {
            Text(model.isComparing ? "No film" : (model.stock.map { "\($0.name) · \($0.subtitle)" } ?? ""))
                .font(.caption2)
                .opacity(0.7)
                .lineLimit(1)
                .contentTransition(.opacity)
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(model.bag.enumerated()), id: \.element.id) { index, stock in
                            rollTile(stock, selected: index == model.stockIndex) {
                                withAnimation(.snappy) { model.stockIndex = index }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .padding(.vertical, 6)
                .background(.black.opacity(0.4), in: .rect(cornerRadius: 14))
                // Live mini-previews of the bag, 4× a second; paused while the shelf covers them.
                .task(id: stripKey) {
                    guard !showingShelf, let previews = shelfPreviews else { return }
                    await previews.run(model.bag, every: .milliseconds(250))
                }

                Button { showingShelf = true } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.footnote.weight(.semibold))
                        .padding(8)
                        .background(.black.opacity(0.4), in: .circle)
                }
                .accessibilityLabel("Film shelf")
                .accessibilityHint("Choose a film to load in place of the current roll")
            }
        }
        .padding(.bottom, 4)
    }

    /// Restarts the strip's preview loop when the bag changes or the shelf opens/closes.
    private var stripKey: String { (showingShelf ? "paused|" : "live|") + model.bagIDs.joined(separator: ",") }

    /// One roll in the bag: a live tile of the scene on that film, and its short name.
    private func rollTile(_ stock: Stock, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Group {
                    if let image = shelfPreviews?.images[stock.id] {
                        Image(decorative: image, scale: 1).resizable()
                    } else {
                        Rectangle().fill(.white.opacity(0.15))
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(.rect(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.white, lineWidth: selected ? 2 : 0)
                }
                Text(stock.shortName)
                    .font(.caption2.weight(selected ? .bold : .regular))
                    .lineLimit(1)
                    .frame(maxWidth: 64)
            }
            .opacity(selected ? 1 : 0.7)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(stock.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var bottomBar: some View {
        HStack {
            Group {
                if let last = model.lastShot {
                    ShareLink(item: last) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.title2)
                    }
                } else {
                    Color.clear
                }
            }
            .frame(width: 60, height: 60)

            Spacer()

            Button {
                Task { await model.shoot() }
            } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    Circle().fill(.white).frame(width: 62, height: 62)
                        .opacity(model.isCapturing ? 0.4 : 1)
                }
            }
            .disabled(!model.canShoot)
            .accessibilityLabel("Shutter")

            Spacer()
            // Hold to see the scene without the film look.
            Image(systemName: model.isComparing ? "eye.slash" : "eye")
                .font(.title2)
                .frame(width: 60, height: 60)
                .contentShape(.rect)
                .onLongPressGesture(minimumDuration: 0, perform: {}, onPressingChanged: { model.isComparing = $0 })
                .accessibilityLabel("Hold to compare without film")
        }
        .padding(.bottom, 8)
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
