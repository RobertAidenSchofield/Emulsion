import Metal
import Observation
import Photos
import SwiftUI

/// The settings stored with a Photos edit (PHAdjustmentData), so reopening restores them.
struct FilmEdit: Codable, Equatable, Sendable {
    static let formatIdentifier = "dev.emulsion.Emulsion.edit"
    /// Edits saved before the rename to Emulsion; still read, never written.
    static let legacyFormatIdentifiers: Set<String> = ["dev.filmy.Filmy.edit"]
    static let formatVersion = "1"

    var film = "kodak_portra_400"
    var exposureEV = 0.0
    var warmth = 0.0
    var look = FilmLook.neutral
    /// Kept so re-rendering a reopened edit gives the same grain.
    var grainSeed = UInt32.random(in: .min ... .max)

    var settings: DevelopSettings {
        // Library photos are already exposed: no Lab re-metering, exposure only from the slider.
        DevelopSettings(autoExposure: false, exposureEV: exposureEV, grainSeed: grainSeed, warmth: warmth, look: look)
    }
}

@MainActor @Observable
final class PhotoEditorModel {
    let source: FilmSource
    let catalogue: FilmCatalogue?
    let device: MTLDevice?
    private let developer: FilmDeveloper?
    private let original: FilmEdit?
    private(set) var edit: FilmEdit
    private(set) var preview: CGImage?
    private(set) var isRendering = false
    private(set) var isSpectral = false
    private(set) var message: String?
    private var renderTask: Task<Void, Never>?

    /// Extensions get far less memory than apps: the spectral engine renders at most 8 MP here
    /// and is scaled back to the photo's size.
    static let spectralMaxPixels = 8_000_000

    init(source: FilmSource, edit: FilmEdit?, placeholder: CGImage?) {
        self.source = source
        self.preview = placeholder
        self.original = edit
        self.edit = edit ?? FilmEdit()
        catalogue = try? FilmCatalogue.load()
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        developer = device.flatMap { d in
            d.makeDefaultLibrary().flatMap { try? FilmDeveloper(device: d, library: $0, spectralMaxPixels: Self.spectralMaxPixels) }
        }
        if catalogue == nil { message = "Emulsion's film data is missing. Open the Emulsion app once, then try again." }
    }

    var stock: Stock? { catalogue?.stock(edit.film) }
    var isDirty: Bool { edit != original }

    func setStock(_ stock: Stock) {
        edit.film = stock.id
        requestPreview()
    }

    func update(_ change: @escaping (inout FilmEdit, Double) -> Void) -> (Double) -> Void {
        { [weak self] value in
            guard let self else { return }
            change(&self.edit, value)
            self.requestPreview()
        }
    }

    func requestPreview(immediately: Bool = false) {
        renderTask?.cancel()
        renderTask = Task {
            if !immediately { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled, let stock, let developer else { return }
            isRendering = true
            defer { isRendering = false }
            do {
                let result = try await developer.preview(source, stock: stock, settings: edit.settings, maxPixels: 2_000_000)
                guard !Task.isCancelled else { return }
                preview = result.image
                isSpectral = result.engine == "spectral"
                message = nil
            } catch {
                message = error.localizedDescription
            }
        }
    }

    /// Full-size render into Photos' output, with the settings as adjustment data.
    func render(into output: PHContentEditingOutput) async throws {
        guard let stock, let developer, case .image(let url, let orientation) = source else {
            throw DevelopError.unreadableRAW
        }
        let size = CIImage(contentsOf: url)?.oriented(forExifOrientation: orientation).extent.size
        let result = try await developer.develop(source, stock: stock, settings: edit.settings, quality: 0.95, outputSize: size)
        try result.jpeg.write(to: output.renderedContentURL, options: .atomic)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: FilmEdit.formatIdentifier,
                                                 formatVersion: FilmEdit.formatVersion,
                                                 data: try JSONEncoder().encode(edit))
        await developer.releasePreview()
    }

    func neutralFrame() async -> CameraFrameSnapshot? {
        try? await developer?.neutralPreviewFrame(exposureEV: edit.exposureEV)
    }

    func release() {
        renderTask?.cancel()
        Task { [developer] in await developer?.releasePreview() }
    }
}

struct PhotoEditorView: View {
    let model: PhotoEditorModel
    @State private var showingShelf = false
    @State private var shelfPreviews: ShelfPreviews?

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                if let image = model.preview {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                }
                if model.isRendering {
                    ProgressView().tint(.white).padding(8).background(.black.opacity(0.4), in: .circle)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(8)
                }
            }
            .frame(maxHeight: .infinity)

            if let message = model.message {
                Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            filmStrip
            sliders
        }
        .padding(.vertical)
        .background(.black)
        .foregroundStyle(.white)
        .sheet(isPresented: $showingShelf) {
            if let catalogue = model.catalogue, let previews = shelfPreviews {
                ShelfView(catalogue: catalogue, bagIDs: catalogue.defaultBag, current: model.edit.film,
                          previews: previews) { stock in
                    model.setStock(stock)
                    showingShelf = false
                }
            }
        }
    }

    /// The default bag, the current film if it's elsewhere, and the full shelf.
    private var filmStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                let bag = model.catalogue?.defaultBag.compactMap { model.catalogue?.stock($0) } ?? []
                ForEach(bag + (bag.contains { $0.id == model.edit.film } ? [] : [model.stock].compactMap { $0 })) { stock in
                    let selected = stock.id == model.edit.film
                    Button { model.setStock(stock) } label: {
                        HStack(spacing: 4) {
                            if stock.isSpectral {
                                Image(systemName: "rainbow").symbolRenderingMode(.multicolor).font(.caption2.weight(.bold))
                            }
                            Text(stock.shortName)
                        }
                    }
                    .accessibilityLabel(stock.shortName + (stock.isSpectral ? ", spectral" : ""))
                        .font(.footnote.weight(selected ? .bold : .regular))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(selected ? .white.opacity(0.25) : .white.opacity(0.08), in: .capsule)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Button {
                    if let device = model.device {
                        // Tiles show this photo on every film.
                        shelfPreviews = ShelfPreviews(device: device) { [model] in await model.neutralFrame() }
                        showingShelf = true
                    }
                } label: {
                    Label("Shelf", systemImage: "square.grid.2x2").font(.footnote)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.white.opacity(0.08), in: .capsule)
                }
            }
            .padding(.horizontal)
        }
    }

    private var sliders: some View {
        ScrollView {
            VStack(spacing: 10) {
                LookSlider("Exposure", value: model.edit.exposureEV, range: -2...2, step: 0.1, format: "%+.1f",
                           neutral: 0, onChange: model.update { $0.exposureEV = $1 })
                LookSlider("Warmth", value: model.edit.warmth, range: -1...1, step: 0.05, format: "%+.2f",
                           neutral: 0, onChange: model.update { $0.warmth = $1 })
                Group {
                    LookSlider("Grain", value: model.edit.look.grain, range: 0...2, step: 0.05, format: "%.2f×",
                               neutral: 1, onChange: model.update { $0.look.grain = $1 })
                    LookSlider("Halation", value: model.edit.look.halation, range: 0...3, step: 0.05, format: "%.2f×",
                               neutral: 1, onChange: model.update { $0.look.halation = $1 })
                    DisclosureGroup("Lab") {
                        VStack(spacing: 10) {
                            LookSlider("Print exposure", value: model.edit.look.printExposureEV, range: -1...1, step: 0.05,
                                       format: "%+.2f", neutral: 0, onChange: model.update { $0.look.printExposureEV = $1 })
                            LookSlider("Yellow filter", value: model.edit.look.yellowCC, range: -40...40, step: 1,
                                       format: "%+.0f CC", neutral: 0, onChange: model.update { $0.look.yellowCC = $1 })
                            LookSlider("Magenta filter", value: model.edit.look.magentaCC, range: -40...40, step: 1,
                                       format: "%+.0f CC", neutral: 0, onChange: model.update { $0.look.magentaCC = $1 })
                            if model.isSpectral {
                                LookSlider("Couplers", value: model.edit.look.couplers, range: 0...2, step: 0.05,
                                           format: "%.2f×", neutral: 1, onChange: model.update { $0.look.couplers = $1 })
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.footnote)
                }
            }
            .padding(.horizontal)
        }
        .frame(maxHeight: 220)
    }
}
