import ImageIO
import Metal
import Observation
import Photos
import SwiftUI
import UniformTypeIdentifiers

/// Owned by the collection so folding the display cannot discard an edit.
@MainActor @Observable
final class EditSession {
    var draft: DevelopModel?
    var destination: (() -> Void)?
    var asking = false

    func leave(_ action: @escaping () -> Void) {
        guard draft?.isSaving != true else { return }
        if draft?.hasChanges == true {
            destination = action
            asking = true
        } else {
            close(action)
        }
    }

    func close(_ action: () -> Void) {
        draft?.release()
        draft = nil
        destination = nil
        action()
    }
}

/// Phones keep one adjustment below the image. Wider and folded layouts keep the
/// detailed tools beside the same draft, with a separate negative where space allows.
struct DevelopView: View {
    let shot: Shot
    let model: CameraModel
    @Bindable var session: EditSession
    var closePane: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    @State private var confirmingRevert = false
    @Environment(\.dynamicTypeSize) private var typeSize
    private var edit: DevelopModel? { session.draft }
    @State private var tiles: ShelfPreviews?
    @State private var showingShelf = false
    @State private var showingExport = false
    @State private var showMixer = false
    @State private var bookDefaulted = false
    /// Whether a slider is being dragged: Reset waits until the finger lifts.
    @State private var sliders = SliderActivity()

    var body: some View {
        Group {
            if let edit, edit.shot == shot {
                content(edit).disabled(edit.isSaving)
            } else if model.developer == nil || model.catalogue == nil {
                ContentUnavailableView("Editing unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text("Reopen Emulsion to try again."))
            } else { ProgressView() }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(Em.ink)
        .environment(\.colorScheme, .dark)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.black, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task {
            if let developer = model.developer, let catalogue = model.catalogue {
                let e: DevelopModel
                if let edit, edit.shot == shot { e = edit }
                else {
                    e = DevelopModel(shot: shot, developer: developer, catalogue: catalogue, didSave: { [model, shot] in model.editSaved(shot) })
                    session.draft = e
                }
                // Film tiles show this photo (not the live camera) through every film.
                if let device = model.renderer?.device ?? MTLCreateSystemDefaultDevice() {
                    tiles = ShelfPreviews(device: device) { [e] in await e.neutralFrame() }
                }
                e.requestPreview(immediately: true)
                await e.loadTitle()
            }
        }
        .environment(sliders)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    session.leave {
                        if let closePane { closePane() } else { dismiss() }
                    }
                } label: {
                    if toolbarVerticalEdge != nil {
                        Label("Cancel", systemImage: "xmark")
                    } else {
                        Text("Cancel").foregroundStyle(.white)
                    }
                }
                .disabled(edit?.isSaving == true)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .confirmationDialog("Save changes before leaving?", isPresented: $session.asking, titleVisibility: .visible) {
            Button("Save here") {
                guard let action = session.destination, let edit else { return }
                Task {
                    if await edit.save() { session.close(action) }
                    else { session.destination = nil }
                }
            }
            Button("Discard changes", role: .destructive) {
                if let action = session.destination { session.close(action) }
            }
            Button("Keep editing", role: .cancel) { session.destination = nil }
        }
        .confirmationDialog("Discard changes since the last save?", isPresented: $confirmingRevert, titleVisibility: .visible) {
            Button("Revert", role: .destructive) { edit?.revert() }
            Button("Keep editing", role: .cancel) {}
        }
        .preference(key: HidesCollectionHeaderKey.self, value: true)
    }

    // MARK: Layout

    @ViewBuilder
    private func content(_ edit: DevelopModel) -> some View {
        GeometryReader { geo in
            let division = geo.reservedRegions(kind: .division).first(where: { $0.isActive && ($0.frame.width > 0 || $0.frame.height > 0) })?.frame
            let verticalFold = division.flatMap { $0.height > $0.width ? $0 : nil }
            let horizontalFold = division.flatMap { $0.width > $0.height ? $0 : nil }
            let wide = verticalFold != nil || (horizontalFold == nil && (horizontalSizeClass == .regular || geo.size.width > geo.size.height))
            if let fold = horizontalFold {
                // Tabletop: picture on the upper tilted screen, Hybrid controls on the stable lower base.
                VStack(spacing: 0) {
                    photoPane(edit, both: false, stacked: false)
                        .padding(.horizontal, Em.space4)
                        .padding(.vertical, Em.space2)
                        .frame(height: max(fold.minY, 120))
                        .overlay(alignment: .top) { messageBanner(edit) }
                    Color.clear
                        .frame(height: max(fold.height, 12))
                        .overlay(alignment: .top) { Em.line.opacity(0.45).frame(height: 1) }
                        .overlay(alignment: .bottom) { Em.line.opacity(0.45).frame(height: 1) }
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if edit.adjustment != nil {
                            adjustmentPanel(edit)
                        } else {
                            ScrollView {
                                toolPane(edit, columns: typeSize.isAccessibilitySize ? 1 : 2)
                                    .padding(.horizontal, Em.space4).padding(.vertical, Em.space2)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                        Spacer(minLength: 0)
                        editNavigation(edit)
                    }
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color.black)
            } else if wide {
                let inspectorWidth = min(max(geo.size.width * 0.38, 300), 400)
                let photoWidth = verticalFold?.minX ?? max(geo.size.width - inspectorWidth, 0)
                HStack(spacing: 0) {
                    photoPane(edit, both: true, stacked: geo.size.height > photoWidth)
                        .padding(Em.space3)
                        .frame(width: photoWidth)
                        .overlay(alignment: .top) { messageBanner(edit) }
                    if let fold = verticalFold {
                        Color.clear.frame(width: fold.width)
                    } else {
                        Em.line.opacity(0.45).frame(width: 1)
                    }
                    VStack(spacing: 0) {
                        if edit.adjustment != nil {
                            adjustmentPanel(edit)
                            Em.line.opacity(0.45).frame(height: 1).padding(.top, Em.space2)
                            ScrollView {
                                wideAdjustmentList(edit)
                                    .padding(.horizontal, Em.space4)
                                    .padding(.vertical, Em.space3)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: Em.space4) {
                                    toolPane(edit, columns: 1)
                                }
                                .padding(.horizontal, Em.space4)
                                .padding(.vertical, Em.space3)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                        Em.line.opacity(0.45).frame(height: 1)
                        editNavigation(edit)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                }
                .onAppear {
                    // Open like a book: the negative on the page beside the print, once.
                    if verticalFold != nil, !bookDefaulted { bookDefaulted = true; edit.showNegativeInLab = true }
                }
            } else {
                VStack(spacing: 0) {
                    photoPane(edit, both: false, stacked: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) { messageBanner(edit) }
                    if edit.adjustment != nil {
                        adjustmentPanel(edit)
                    } else {
                        ScrollView {
                            toolPane(edit, columns: typeSize.isAccessibilitySize ? 1 : 2)
                                .padding(.horizontal, 14).padding(.vertical, 6)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: min(geo.size.height * 0.4, typeSize.isAccessibilitySize ? 275 : 190))
                    }
                    editNavigation(edit)
                }
            }
        }
        .toolbar {
            if toolbarVerticalEdge != nil {
                // On iPhone Duo (outer screen / inner landscape), symbol-backed items move into the
                // 84 pt vertical bar, removing the horizontal top bar to give the photo more height.
                ToolbarItemGroup(placement: .topBarTrailing) {
                    exportMenu(edit, useSymbol: true)
                    toolsMenu(edit, useSymbol: true)
                }
            } else {
                ToolbarItem(placement: .principal) {
                    toolsMenu(edit, useSymbol: false)
                }
                ToolbarItem(placement: .topBarTrailing) { exportMenu(edit, useSymbol: false) }
                    .sharedBackgroundVisibility(.hidden)
            }
        }
        .sheet(isPresented: $showMixer) {
            NavigationStack {
                ScrollView { MixerControls(edit: edit, columns: 1).padding() }
                    .navigationTitle("Color mixer")
                    .toolbar { Button("Done") { showMixer = false } }
            }
            .environment(sliders).preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showingExport) {
            ExportSheet(edit: edit)
        }
        .sheet(isPresented: $showingShelf) {
            if let tiles {
                ShelfView(catalogue: edit.catalogue, bagIDs: model.bagIDs, current: edit.recipe.film,
                          previews: tiles) { stock in
                    edit.setStock(stock)
                    showingShelf = false
                }
            }
        }
    }

    private func toolsMenu(_ edit: DevelopModel, useSymbol: Bool) -> some View {
        Menu {
            if let adjustment = edit.adjustment {
                Section(edit.tool.displayName) {
                    ForEach(edit.adjustments, id: \.self) { option in
                        Button { edit.chooseAdjustment(option) } label: {
                            if option == adjustment { Label(option.rawValue, systemImage: "checkmark") }
                            else { Text(option.rawValue) }
                        }
                    }
                }
                Button("Reset \(adjustment.rawValue)") { edit.adjust(0) }
            }
            if edit.tool != .film && edit.isChanged(edit.tool) {
                Button("Reset \(edit.tool.displayName)") { edit.reset(edit.tool) }
            }
            Section("More tools") {
                Button("Effects", systemImage: EditTool.effects.symbol) { edit.tool = .effects }
                Button("Lab", systemImage: EditTool.lab.symbol) { edit.tool = .lab }
                Button("Color mixer", systemImage: "slider.horizontal.3") { showMixer = true }
            }
        } label: {
            if useSymbol {
                Label(edit.adjustment?.rawValue ?? edit.tool.displayName, systemImage: "slider.horizontal.3")
            } else {
                HStack(spacing: 5) {
                    Text(edit.adjustment?.rawValue ?? edit.tool.displayName).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .foregroundStyle(.white)
            }
        }
        .disabled(edit.isSaving)
    }

    private func exportMenu(_ edit: DevelopModel, useSymbol: Bool) -> some View {
        Menu {
            if edit.isDirty {
                Button("Save here", systemImage: "checkmark") { Task { await edit.save() } }
            }
            Button("Save to Photos", systemImage: "photo.on.rectangle") { Task { await edit.saveToPhotos() } }
            Button("Export & Share…", systemImage: "square.and.arrow.up") { showingExport = true }
            if edit.hasChanges {
                Button("Revert", systemImage: "arrow.uturn.backward") { confirmingRevert = true }
            } else if shot.isDeveloped {
                ShareLink("Share JPEG…", item: shot.jpeg)
            }
        } label: {
            if edit.isSaving {
                ProgressView().tint(Em.amber)
            } else if useSymbol {
                Label("Save", systemImage: "checkmark").tint(Em.amber)
            } else {
                Text("Save").foregroundStyle(Em.amber)
            }
        }
        .accessibilityLabel("Save and export")
        .disabled(edit.isSaving)
    }

    @ViewBuilder
    private func messageBanner(_ edit: DevelopModel) -> some View {
        if let message = edit.message {
            Text(message).font(.subheadline).foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.black.opacity(0.82), in: .capsule)
                .padding(.top, 8)
                .allowsHitTesting(false)
        }
    }

    /// Hybrid parameter selector for the regular-width inspector: mirrors the active
    /// `AdjustmentScale` and stays in sync with swipe gestures and the top menu.
    private func wideAdjustmentList(_ edit: DevelopModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(edit.adjustments, id: \.self) { option in
                let selected = edit.adjustment == option
                let changed = abs(edit.value(for: option)) > 0.0001
                Button {
                    withAnimation(.easeOut(duration: 0.14)) { edit.chooseAdjustment(option) }
                } label: {
                    HStack(spacing: Em.space2) {
                        Circle()
                            .fill(changed ? Em.amber : .clear)
                            .frame(width: 6, height: 6)
                        Text(option.rawValue)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Em.amber : .white)
                        Spacer()
                        Text(edit.formattedValue(for: option))
                            .font(Em.readout)
                            .foregroundStyle(selected ? Em.amber : (changed ? .white : Em.inkMuted))
                    }
                    .padding(.horizontal, Em.space3)
                    .frame(minHeight: Em.tapMin)
                    .background(selected ? Em.surface : .clear, in: .rect(cornerRadius: Em.radiusSm))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }

            if edit.tool == .colour {
                Button { showMixer = true } label: {
                    HStack(spacing: Em.space2) {
                        Image(systemName: "slider.horizontal.3").foregroundStyle(Em.amber)
                        Text("Color mixer").font(.subheadline).foregroundStyle(.white)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Em.inkMuted)
                    }
                    .padding(.horizontal, Em.space3)
                    .frame(minHeight: Em.tapMin)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.top, Em.space2)
            }

            if edit.isChanged(edit.tool) {
                Button("Reset \(edit.tool.displayName.lowercased())") { edit.reset(edit.tool) }
                    .font(Em.label).foregroundStyle(Em.amber)
                    .padding(.horizontal, Em.space3)
                    .frame(minHeight: Em.tapMin)
                    .padding(.top, Em.space1)
            }
        }
    }

    private func adjustmentPanel(_ edit: DevelopModel) -> some View {
        let compactDuo = toolbarVerticalEdge != nil && horizontalSizeClass == .compact
        return VStack(spacing: 0) {
            if compactDuo, let name = edit.adjustment?.rawValue {
                Button { edit.listPinned.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(name).font(Em.label).foregroundStyle(Em.inkMuted)
                        Text(edit.adjustmentText).font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                    }
                    .frame(minHeight: 36)
                }
                .buttonStyle(.plain)
                .onTapGesture(count: 2) { edit.adjust(0) }
            } else {
                Text(edit.adjustmentText)
                    .font(.title.monospacedDigit()).foregroundStyle(.white)
                    .frame(minHeight: 44)
                    .onTapGesture(count: 2) { edit.adjust(0) }
            }
            AdjustmentScale(value: edit.adjustmentValue, limit: edit.adjustmentLimit,
                            step: edit.adjustmentStep, label: edit.adjustment?.rawValue ?? "",
                            readout: edit.adjustmentText, change: edit.adjust)
                .simultaneousGesture(DragGesture(minimumDistance: 2)
                    .onChanged { _ in
                        edit.listPinned = false
                        edit.movingRuler = true
                    }
                    .onEnded { _ in edit.movingRuler = false })
                .onDisappear { edit.movingRuler = false }
        }
        .padding(.horizontal, 18).padding(.top, compactDuo ? 6 : 12)
    }

    private func editNavigation(_ edit: DevelopModel) -> some View {
        let primary: [EditTool] = [.film, .light, .colour, .crop]
        let compactDuo = toolbarVerticalEdge != nil && horizontalSizeClass == .compact
        return HStack(spacing: 0) {
            ForEach(primary, id: \.self) { tool in
                Button {
                    if edit.tool == tool, edit.adjustment != nil {
                        edit.listPinned.toggle()
                    } else {
                        edit.tool = tool
                    }
                } label: {
                    VStack(spacing: compactDuo ? 3 : 5) {
                        Image(systemName: tool == .colour ? "circle.grid.2x2" : tool.symbol)
                            .font(compactDuo ? .title3.weight(.light) : .title2.weight(.light))
                        Text(tool == .colour ? "Color" : tool.rawValue)
                            .font(compactDuo ? .caption : .subheadline).lineLimit(1).minimumScaleFactor(0.65)
                    }
                    .frame(maxWidth: .infinity, minHeight: compactDuo ? 54 : 68)
                    .contentShape(.rect)
                }
                .foregroundStyle(edit.tool == tool ? Em.amber : .white)
                .accessibilityAddTraits(edit.tool == tool ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, compactDuo ? 2 : 6)
    }

    // MARK: Photo

    /// The print; with "Show the negative" on, the negative too (beside it when there's room,
    /// in its place on a phone).
    @ViewBuilder
    private func photoPane(_ edit: DevelopModel, both: Bool, stacked: Bool) -> some View {
        let negative = edit.showNegativeInLab && edit.isSpectral && edit.tool == .lab
        if edit.tool == .crop {
            if let image = edit.preview, edit.previewIsUncropped {
                CropCanvas(image: image, rect: edit.recipe.edit.crop ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                           aspect: edit.recipe.edit.cropAspect) { edit.setCrop($0) }
            } else {
                Em.surface.clipShape(.rect(cornerRadius: Em.radiusMd)).overlay { ProgressView().tint(Em.ink) }
            }
        } else if negative && both {
            let layout = stacked ? AnyLayout(VStackLayout(spacing: Em.space3)) : AnyLayout(HStackLayout(spacing: Em.space3))
            layout {
                photo(edit.negative, caption: "Negative", edit: edit, compare: false)
                photo(edit.preview, caption: "Print", edit: edit, compare: true)
            }
        } else if negative {
            photo(edit.negative, caption: "Negative", edit: edit, compare: false)
        } else {
            photo(edit.preview, caption: nil, edit: edit, compare: true)
        }
    }

    /// The photo fills the space it's given at its own shape: no letterbox box around it, so a
    /// landscape frame on a tall screen doesn't spend half the height on empty bands. Pinch or
    /// double-tap to zoom; touch and hold to compare.
    private func photo(_ image: CGImage?, caption: String?, edit: DevelopModel, compare: Bool) -> some View {
        Group {
            if let shown = (compare && edit.isComparing) ? (edit.neutral ?? image) : image {
                DevelopPhoto(image: shown, caption: caption, compare: compare, edit: edit)
            } else {
                Em.surface.clipShape(.rect(cornerRadius: Em.radiusMd)).overlay { ProgressView().tint(Em.ink) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Film

    /// The bag first, then every other film by group: this photo through each, tap to switch.
    private func stripStocks(_ edit: DevelopModel) -> [Stock] {
        let catalogue = edit.catalogue
        var ids = edit.suggestions.map(\.stockID) + model.bagIDs.filter { id in !edit.suggestions.contains { $0.stockID == id } }
        if !ids.contains(edit.recipe.film) { ids.insert(edit.recipe.film, at: 0) }
        let first = ids.compactMap(catalogue.stock)
        let rest = catalogue.groups.flatMap { g in catalogue.stocks.filter { $0.group == g && !ids.contains($0.id) } }
        return first + rest
    }

    private func filmStrip(_ edit: DevelopModel) -> some View {
        let stocks = stripStocks(edit)
        return VStack(alignment: .leading, spacing: Em.space2) {
            let heading = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
            heading {
                Text(edit.stock?.name ?? "").font(Em.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityHint(edit.stock?.tagline ?? "")
                if !typeSize.isAccessibilitySize && edit.stock?.isSpectral == true { SpectralMark(iconOnly: true) }
                Spacer()
                if FilmIntelligence.isAvailable {
                    Button { Task { await edit.suggestFilms() } } label: {
                        if edit.isSuggesting { ProgressView().tint(Em.amberInk) } else { Label("Suggest", systemImage: "sparkles") }
                    }
                    .font(Em.label).foregroundStyle(Em.amberInk)
                    .frame(minHeight: Em.tapMin)
                    .disabled(edit.isSuggesting)
                    .padding(.trailing, Em.space2)
                }
                Button("All films") { showingShelf = true }
                    .font(Em.label).foregroundStyle(Em.amberInk)
                    .frame(minHeight: Em.tapMin)
                    .disabled(tiles == nil)
            }
            if edit.spectralFellBack {
                Label("The spectral engine didn't load, so this film is on the colour profile engine. Grain and halation are approximated.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(Em.callout).foregroundStyle(Em.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !edit.suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Em.space2) {
                        ForEach(edit.suggestions) { s in
                            if let stock = edit.catalogue.stock(s.stockID) {
                                Button { edit.setStock(stock) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(stock.shortName).font(Em.label)
                                        Text(s.reason).font(.caption).foregroundStyle(Em.inkMuted).lineLimit(2)
                                    }
                                    .frame(width: 180, alignment: .leading)
                                    .padding(.horizontal, Em.space3).padding(.vertical, Em.space2)
                                    .foregroundStyle(stock.id == edit.recipe.film ? Em.amberInk : Em.ink)
                                    .background(stock.id == edit.recipe.film ? Em.amberSoft : Em.surfaceRaised, in: .rect(cornerRadius: Em.radiusSm))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(stock.name). \(s.reason)")
                            }
                        }
                    }
                }
                .scrollClipDisabled()
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: Em.space2) {
                        ForEach(stocks) { stock in
                            filmTile(stock, selected: stock.id == edit.recipe.film) { edit.setStock(stock) }
                                .id(stock.id)
                        }
                    }
                }
                .scrollClipDisabled()
                .onAppear { proxy.scrollTo(edit.recipe.film, anchor: .center) }
            }
        }
        .task(id: stocks.map(\.id)) { await tiles?.run(stocks, every: .milliseconds(300)) }
    }

    private func filmTile(_ stock: Stock, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Em.space1) {
                Group {
                    if let image = tiles?.images[stock.id] { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                    else { Em.surfaceRaised }
                }
                .frame(width: 84, height: 84)
                .clipShape(.rect(cornerRadius: Em.radiusSm))
                .overlay(RoundedRectangle(cornerRadius: Em.radiusSm)
                    .strokeBorder(selected ? Em.amber : Em.line, lineWidth: selected ? 2 : 1))
                .overlay(alignment: .topLeading) {
                    // In the bag: a small dot, not a line of text.
                    if model.bagIDs.contains(stock.id) { Circle().fill(Em.amber).frame(width: 7, height: 7).padding(6) }
                }
                .overlay(alignment: .bottomLeading) {
                    if stock.isSpectral { SpectralMark().padding(4) }
                }
                Text(stock.shortName).font(Em.label).lineLimit(1)
                    .foregroundStyle(selected ? Em.amberInk : Em.ink)
                    .frame(width: 84, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(stock.name + (stock.isSpectral ? ", spectral" : "") + (model.bagIDs.contains(stock.id) ? ", in bag" : ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Tools

    @ViewBuilder
    private func toolPane(_ edit: DevelopModel, columns: Int) -> some View {
        if edit.tool != .film {
            ResetRow(tool: edit.tool, changed: edit.isChanged(edit.tool)) { edit.reset(edit.tool) }
                .id(edit.tool)
        }
        switch edit.tool {
        case .film: filmStrip(edit)
        case .crop: cropControls(edit)
        case .light: lightControls(edit, columns: columns)
        case .colour: colourControls(edit, columns: columns)
        case .effects: effectsControls(edit, columns: columns)
        case .lab: LabControls(edit: edit, model: model)
        }
    }

    private func sliderGrid<C: View>(columns: Int, @ViewBuilder _ content: () -> C) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Em.space6), count: columns),
                  alignment: .leading, spacing: Em.space4) { content() }
    }

    /// A −100…+100 slider over a −1…1 edit value.
    private func editSlider(_ title: String, _ edit: DevelopModel, _ key: WritableKeyPath<PhotoEdit, Double>,
                            range: ClosedRange<Double> = -100...100) -> some View {
        LookSlider(title, value: edit.recipe.edit[keyPath: key] * 100, range: range, step: 1,
                   format: range.lowerBound < 0 ? "%+.0f" : "%.0f", neutral: 0) { v in
            edit.setEdit { $0[keyPath: key] = v / 100 }
        }
    }

    private func cropControls(_ edit: DevelopModel) -> some View {
        VStack(alignment: .leading, spacing: Em.space4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Em.space2) {
                    ForEach(CropAspect.allCases, id: \.self) { aspect in
                        let on = edit.cropAspectChoice == aspect
                        Button(aspect.label) { edit.setAspect(aspect) }
                            .font(Em.label)
                            .padding(.horizontal, Em.space3)
                            .frame(minHeight: 36)
                            .foregroundStyle(on ? Em.amberInk : Em.ink)
                            .background(on ? Em.amberSoft : Em.surfaceRaised, in: .capsule)
                            .overlay(Capsule().strokeBorder(on ? Em.amber : .clear, lineWidth: 1))
                            .disabled(!edit.previewIsUncropped)
                            .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            .scrollClipDisabled()
            LookSlider("Straighten", value: edit.recipe.edit.straighten, range: -45...45, step: 0.5, format: "%+.1f°",
                       neutral: 0) { v in edit.setEdit { $0.straighten = v } }
            HStack(spacing: Em.space3) {
                Button { edit.rotate() } label: { Label("Rotate", systemImage: "rotate.right") }
                    .buttonStyle(EmButtonStyle(kind: .standard))
                Button { edit.flip() } label: { Label("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") }
                    .buttonStyle(EmButtonStyle(kind: .standard))
            }
            Text("Drag the corners to crop, or inside the frame to move it.")
                .font(Em.callout).foregroundStyle(Em.inkMuted)
        }
    }

    private func lightControls(_ edit: DevelopModel, columns: Int) -> some View {
        sliderGrid(columns: columns) {
            LookSlider("Exposure", value: edit.recipe.exposureEV, range: -2...2, step: 0.1, format: "%+.1f EV",
                       neutral: 0) { edit.setExposure($0) }
            editSlider("Contrast", edit, \.contrast)
            editSlider("Highlights", edit, \.highlights)
            editSlider("Shadows", edit, \.shadows)
            editSlider("Whites", edit, \.whites)
            editSlider("Blacks", edit, \.blacks)
        }
    }

    private func colourControls(_ edit: DevelopModel, columns: Int) -> some View {
        VStack(alignment: .leading, spacing: Em.space6) {
            sliderGrid(columns: columns) {
                // Warmth is the RAW white balance (before the film); tint shifts the print.
                LookSlider("Warmth", value: edit.recipe.warmth * 100, range: -100...100, step: 1, format: "%+.0f",
                           neutral: 0, onChange: edit.update { $0.warmth = $1 / 100 })
                editSlider("Tint", edit, \.tint)
                editSlider("Vibrance", edit, \.vibrance)
                editSlider("Saturation", edit, \.saturation)
            }
            MixerControls(edit: edit, columns: columns)
        }
    }

    private func effectsControls(_ edit: DevelopModel, columns: Int) -> some View {
        VStack(alignment: .leading, spacing: Em.space4) {
            sliderGrid(columns: columns) {
                LookSlider("Grain", value: edit.recipe.look.grain, range: 0...2, step: 0.05, format: "%.2f×",
                           neutral: 1, onChange: edit.update { $0.look.grain = $1 })
                LookSlider("Halation", value: edit.recipe.look.halation, range: 0...3, step: 0.05, format: "%.2f×",
                           neutral: 1, onChange: edit.update { $0.look.halation = $1 })
                editSlider("Fade", edit, \.fade, range: 0...100)
                editSlider("Clarity", edit, \.clarity)
                editSlider("Sharpness", edit, \.sharpness, range: 0...100)
                editSlider("Vignette", edit, \.vignette)
                editSlider("Light leak", edit, \.lightLeak, range: 0...100)
            }
            VStack(alignment: .leading, spacing: Em.space2) {
                Text("Border").font(Em.label)
                Picker("Border", selection: Binding(get: { edit.recipe.edit.border },
                                                    set: { b in edit.setEdit { $0.border = b } })) {
                    Text("None").tag(PhotoEdit.Border.none)
                    Text("White").tag(PhotoEdit.Border.white)
                    Text("Black").tag(PhotoEdit.Border.black)
                }
                .pickerStyle(.segmented)
            }
        }
    }
}

/// One zoomable photo in Develop, with its caption and hints laid over the picture itself (not
/// the space around it). Zoomed in, the compare hint gives way to the zoom level.
private struct DevelopPhoto: View {
    let image: CGImage
    let caption: String?
    let compare: Bool
    let edit: DevelopModel
    @State private var zoom: CGFloat = 1
    @State private var requestedZoom: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let a = CGFloat(image.width) / CGFloat(max(image.height, 1))
            let w = min(geo.size.width, geo.size.height * a), h = w / a
            ZStack {
                ZoomablePhoto(image: image, cornerRadius: 0,
                              onPress: compare ? { edit.setComparing($0) } : nil,
                              onZoom: { z in if abs(z - zoom) > 0.01 { zoom = z } },
                              requestedZoom: requestedZoom,
                              onAdjustment: compare && edit.adjustment != nil ? { delta, width in
                                  edit.dragAdjustment(delta, width: width)
                              } : nil)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(caption ?? "Photo")
                    .accessibilityValue("\(Int(zoom * 100)) percent")
                    .accessibilityAdjustableAction { direction in
                        requestedZoom = min(8, max(1, zoom * (direction == .increment ? 2 : 0.5)))
                    }
                    .accessibilityActions {
                        if compare {
                            Button(edit.isComparing ? "Restore film" : "Show unfiltered") {
                                edit.setComparing(!edit.isComparing)
                            }
                        }
                    }
                Color.clear
                    .frame(width: zoom > 1.01 ? geo.size.width : w, height: zoom > 1.01 ? geo.size.height : h)
                    .overlay(alignment: .topLeading) {
                        if let caption { Text(caption).emEdge(Em.ink).padding(6).background(Em.scrim, in: .capsule).padding(Em.space2) }
                    }
                    .overlay(alignment: .topTrailing) {
                        if edit.isRendering { ProgressView().tint(Em.ink).padding(6).background(Em.scrim, in: .circle).padding(Em.space2) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if zoom > 1.01 {
                            Text(String(format: "%.1f×", zoom)).font(Em.readout)
                                .padding(.horizontal, Em.space3).padding(.vertical, 6)
                                .background(Em.scrim, in: .capsule)
                                .padding(Em.space2)
                        } else if compare && edit.isComparing {
                            Text("Unfiltered")
                                .font(Em.label)
                                .padding(.horizontal, Em.space3).padding(.vertical, 6)
                                .background(Em.scrim, in: .capsule)
                                .padding(Em.space2)
                        }
                    }
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(alignment: .leading) {
                if compare, zoom <= 1.01, !edit.isComparing, let option = edit.adjustment {
                    if edit.choosingAdjustment {
                        adjustmentList(option, size: geo.size)
                    } else if edit.tuningAdjustment {
                        HStack(spacing: 8) {
                            Text(option.rawValue)
                            Text(edit.adjustmentText).foregroundStyle(Em.amber)
                        }
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.black.opacity(0.83), in: .capsule)
                        .padding(.top, 20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
            }
            .onChange(of: zoom > 1.01) { _, zoomed in
                if zoomed { edit.listPinned = false }
            }
        }
    }

    private func adjustmentList(_ selected: PhotoAdjustment, size: CGSize) -> some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(edit.adjustments, id: \.self) { option in
                        let active = option == selected
                        Button { edit.chooseAdjustment(option) } label: {
                            Text(option.rawValue)
                                .font(.subheadline.weight(active ? .semibold : .regular))
                                .foregroundStyle(active ? Em.amber : .white)
                                .padding(.horizontal, 10)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .background(active ? Em.amber.opacity(0.16) : .clear, in: .rect(cornerRadius: 9))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .id(option)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: min(size.width * 0.62, listWidth),
                   height: min(max(0, size.height - 32), CGFloat(edit.adjustments.count) * 44))
            .padding(5)
            .background(.black.opacity(0.88), in: .rect(cornerRadius: 15))
            .padding(.leading, 9)
            .onChange(of: selected, initial: true) { _, option in proxy.scrollTo(option) }
            .allowsHitTesting(edit.listPinned)
            .accessibilityAction(.escape) { edit.listPinned = false }
            .sensoryFeedback(.selection, trigger: selected)
        }
    }

    @ScaledMetric(relativeTo: .subheadline) private var listWidth: CGFloat = 112
}

/// The colour mixer: pick a hue, then move its hue, saturation and luminance.
private struct MixerControls: View {
    let edit: DevelopModel
    let columns: Int
    @State private var band = HueBand.red

    private static let swatches: [HueBand: Color] = [
        .red: Color(hex: 0xe5484d), .orange: Color(hex: 0xf08c2e), .yellow: Color(hex: 0xf2c94c), .green: Color(hex: 0x46a758),
        .aqua: Color(hex: 0x3cc8d8), .blue: Color(hex: 0x3e63dd), .purple: Color(hex: 0x8e4ec6), .magenta: Color(hex: 0xd6409f),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Em.space3) {
            Text("Colour mixer").font(Em.label)
            HStack(spacing: Em.space2) {
                ForEach(HueBand.allCases, id: \.self) { b in
                    let on = b == band
                    let changed = [edit.recipe.edit.mixer.hue, edit.recipe.edit.mixer.saturation, edit.recipe.edit.mixer.luminance]
                        .contains { $0[b.rawValue] != 0 }
                    Button { band = b } label: {
                        Circle().fill(Self.swatches[b] ?? .gray)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().strokeBorder(Em.ink, lineWidth: on ? 2 : 0).padding(-4))
                            .overlay(alignment: .topTrailing) {
                                if changed { Circle().fill(Em.ink).frame(width: 6, height: 6) }
                            }
                            .frame(maxWidth: .infinity, minHeight: Em.tapMin)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(b.name)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Em.space6), count: columns),
                      alignment: .leading, spacing: Em.space4) {
                slider("Hue", \.hue)
                slider("Saturation", \.saturation)
                slider("Luminance", \.luminance)
            }
        }
    }

    private func slider(_ title: String, _ key: WritableKeyPath<HueMixer, [Double]>) -> some View {
        let i = band.rawValue
        return LookSlider("\(band.name) \(title.lowercased())", value: edit.recipe.edit.mixer[keyPath: key][i] * 100,
                          range: -100...100, step: 1, format: "%+.0f", neutral: 0) { v in
            edit.setEdit { $0.mixer[keyPath: key][i] = v / 100 }
        }
    }
}

/// Develop's tools, left to right.
/// "Reset light" over a tool's controls once something in it has changed. It waits for the
/// finger to lift off a slider, so it doesn't appear, and push the sliders down, mid-drag; a tap
/// (a crop preset, a border) shows it at once. Hides as soon as nothing is changed.
private struct ResetRow: View {
    let tool: EditTool
    let changed: Bool
    let reset: () -> Void
    @Environment(SliderActivity.self) private var sliders: SliderActivity?
    @State private var shown = false

    var body: some View {
        Group {
            if shown {
                HStack {
                    Spacer()
                    Button("Reset \(tool.rawValue.lowercased())", action: reset)
                        .font(Em.label).foregroundStyle(Em.amberInk)
                }
                .transition(.opacity)
            }
        }
        .onChange(of: changed, initial: true) { _, now in
            if !now || sliders?.dragging != true { update() }
        }
        .onChange(of: sliders?.dragging) { _, dragging in
            if dragging != true { update() }
        }
    }

    private func update() {
        guard shown != changed else { return }
        withAnimation(.easeOut(duration: 0.2)) { shown = changed }
    }
}

enum PhotoAdjustment: String {
    case exposure = "Exposure", contrast = "Contrast", highlights = "Highlights", shadows = "Shadows"
    case whites = "Whites", blacks = "Blacks", warmth = "Warmth", tint = "Tint"
    case saturation = "Saturation", vibrance = "Vibrance"

    var key: WritableKeyPath<PhotoEdit, Double>? {
        switch self {
        case .contrast: \.contrast
        case .highlights: \.highlights
        case .shadows: \.shadows
        case .whites: \.whites
        case .blacks: \.blacks
        case .tint: \.tint
        case .vibrance: \.vibrance
        case .saturation: \.saturation
        case .exposure, .warmth: nil
        }
    }
}

enum EditTool: String, CaseIterable {
    case film = "Film", crop = "Crop", light = "Light", colour = "Colour", effects = "Effects", lab = "Lab"

    var displayName: String { self == .colour ? "Color" : rawValue }

    var symbol: String {
        switch self {
        case .film: "film"
        case .crop: "crop.rotate"
        case .light: "sun.max"
        case .colour: "circle.hexagongrid"
        case .effects: "sparkle"
        case .lab: "flask"
        }
    }
}

/// Crop aspect presets (width ÷ height); `original` is the picture's own shape.
enum CropAspect: CaseIterable, Hashable {
    case free, original, square, r4x5, r5x4, r3x2, r2x3, r16x9, r9x16

    var label: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .square: "Square"
        case .r4x5: "4:5"
        case .r5x4: "5:4"
        case .r3x2: "3:2"
        case .r2x3: "2:3"
        case .r16x9: "16:9"
        case .r9x16: "9:16"
        }
    }

    var ratio: Double? {
        switch self {
        case .free, .original: nil
        case .square: 1
        case .r4x5: 4 / 5
        case .r5x4: 5 / 4
        case .r3x2: 3 / 2
        case .r2x3: 2 / 3
        case .r16x9: 16 / 9
        case .r9x16: 9 / 16
        }
    }
}

/// The Lab: the meter, print exposure, enlarger filtration, couplers, the paper, the negative.
private struct LabControls: View {
    let edit: DevelopModel
    let model: CameraModel

    var body: some View {
        VStack(alignment: .leading, spacing: Em.space4) {
            Picker("Meter", selection: Binding(get: { edit.recipe.autoExposure }, set: { edit.setAutoExposure($0) })) {
                Text("Lab meter").tag(true)
                Text("iPhone meter").tag(false)
            }
            .pickerStyle(.segmented)
            if edit.isSpectral {
                Toggle("Show the negative", isOn: Binding(get: { edit.showNegativeInLab },
                                                           set: { edit.showNegativeInLab = $0 }))
                    .font(Em.label).tint(Em.amber)
            }
            LookSlider("Print exposure", value: edit.recipe.look.printExposureEV, range: -1...1, step: 0.05,
                       format: "%+.2f", neutral: 0, onChange: edit.update { $0.look.printExposureEV = $1 })
            LookSlider("Yellow filter", value: edit.recipe.look.yellowCC, range: -40...40, step: 1,
                       format: "%+.0f CC", neutral: 0, onChange: edit.update { $0.look.yellowCC = $1 })
            LookSlider("Magenta filter", value: edit.recipe.look.magentaCC, range: -40...40, step: 1,
                       format: "%+.0f CC", neutral: 0, onChange: edit.update { $0.look.magentaCC = $1 })
            if edit.isSpectral {
                LookSlider("Couplers", value: edit.recipe.look.couplers, range: 0...2, step: 0.05,
                           format: "%.2f×", neutral: 1, onChange: edit.update { $0.look.couplers = $1 })
            }
            Text(edit.isSpectral
                 ? "More yellow filtration prints bluer, more magenta prints greener, as in a colour darkroom."
                 : "More yellow filtration prints bluer, more magenta prints greener. This film's print is approximated; couplers and the negative need a film marked Spectral.")
                .font(Em.callout).foregroundStyle(Em.inkMuted)
            if FilmIntelligence.isAvailable {
                VStack(alignment: .leading, spacing: Em.space2) {
                    Button { Task { await edit.explainLab() } } label: {
                        HStack(spacing: Em.space2) {
                            if edit.isExplaining { ProgressView().tint(Em.amberInk) } else { Image(systemName: "sparkles") }
                            Text("Explain these settings")
                        }
                        .font(Em.label).foregroundStyle(Em.amberInk)
                    }
                    .disabled(edit.isExplaining)
                    if let text = edit.labExplanation {
                        Text(text).font(Em.callout).foregroundStyle(Em.ink)
                            .padding(Em.space3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Em.surfaceRaised, in: .rect(cornerRadius: Em.radiusSm))
                    }
                }
            }
            HStack {
                Text("Paper").font(Em.label)
                Spacer()
                Text(edit.stock?.scanFilm == true ? "Slide, scanned" : FilmCatalogue.paperName(edit.stock?.paper))
                    .font(Em.callout).foregroundStyle(Em.inkMuted)
            }
            if let stock = edit.stock {
                Button("Use as default for \(stock.shortName)") {
                    model.setDefaultLook(edit.recipe.look, for: stock)
                    edit.noteDefaultSaved()
                }
                .buttonStyle(EmButtonStyle(kind: .standard))
                .disabled(edit.recipe.look == FilmLookDefaults.look(for: stock.id))
            }
        }
        .padding(.bottom, Em.space4)
    }
}

/// Edit state for one shot. Previews render at ~2.5 MP from a cached decode; Save renders full size.
@MainActor @Observable
final class DevelopModel {
    let shot: Shot
    let catalogue: FilmCatalogue
    private let developer: FilmDeveloper
    private var saved: Recipe
    private let didSave: () -> Void
    private(set) var recipe: Recipe
    private(set) var preview: CGImage?
    /// The developed negative (spectral films), for the Duo book and the Lab.
    private(set) var negative: CGImage?
    var wantsNegative = false {
        didSet { if wantsNegative != oldValue { requestPreview(immediately: true) } }
    }
    var showNegativeInLab = false {
        didSet { wantsNegative = showNegativeInLab }
    }
    /// Hold to compare: the photo without film.
    private(set) var isComparing = false
    private(set) var neutral: CGImage?
    private(set) var isRendering = false
    private(set) var isSaving = false
    private(set) var message: String?
    private(set) var info: String?
    /// The frame's title (Apple Intelligence, from the Roll's analysis), if it has one.
    private(set) var title: String?
    /// Films Apple Intelligence suggests for this photo; empty until asked.
    private(set) var suggestions: [FilmIntelligence.Suggestion] = []
    private(set) var isSuggesting = false
    /// The Lab's settings explained in plain words; cleared when they change.
    private(set) var labExplanation: String?
    private(set) var isExplaining = false
    private var renderTask: Task<Void, Never>?
    /// One grain pattern for the whole edit, so previews don't shimmer between changes.
    private let grainSeed = UInt32.random(in: .min ... .max)

    init(shot: Shot, developer: FilmDeveloper, catalogue: FilmCatalogue, didSave: @escaping () -> Void) {
        self.didSave = didSave
        self.shot = shot
        self.developer = developer
        self.catalogue = catalogue
        let recipe = shot.recipe() ?? Recipe(film: catalogue.defaultBag.first ?? "kodak_portra_400", paper: nil,
                                             rawKind: "RAW", capturedAt: .now)
        self.saved = recipe
        self.recipe = recipe
    }

    var stock: Stock? { catalogue.stock(recipe.film) }
    var hasChanges: Bool { recipe != saved }
    var isDirty: Bool { hasChanges || !shot.isDeveloped }

    func setStock(_ stock: Stock) {
        recipe.film = stock.id
        recipe.paper = stock.paper
        recipe.scanFilm = stock.scanFilm
        requestPreview()
    }

    func setExposure(_ ev: Double) {
        recipe.exposureEV = (ev * 10).rounded() / 10
        requestPreview()
    }

    func setAutoExposure(_ on: Bool) {
        recipe.autoExposure = on
        requestPreview()
    }

    /// Setter for a recipe field, for the look sliders: applies the change and re-previews.
    func update(_ change: @escaping (inout Recipe, Double) -> Void) -> (Double) -> Void {
        { [weak self] value in
            guard let self else { return }
            change(&self.recipe, value)
            self.requestPreview()
        }
    }

    /// Whether the current film renders with the spectral engine (couplers, the negative; other
    /// films approximate grain, halation and the print).
    private(set) var isSpectral = false
    /// The film the last preview was rendered with (`isSpectral` is about that render).
    private(set) var renderedFilm: String?
    /// A Spectral film that rendered on the LUT engine: its spectral data didn't load.
    var spectralFellBack: Bool { stock?.isSpectral == true && renderedFilm == recipe.film && !isSpectral }

    // MARK: Editor

    /// The open tool. The crop tool shows the whole picture with its crop frame over it.
    /// `-EmulsionTool crop` (launch argument) opens on another tool: screenshots and UI checks.
    var tool = EditTool(rawValue: UserDefaults.standard.string(forKey: "EmulsionTool")?.capitalized ?? "") ?? .light {
        didSet {
            guard tool != oldValue else { return }
            adjustmentIndex = 0
            listPinned = false
            drag = nil
            if (tool == .crop) != (oldValue == .crop) { requestPreview(immediately: true) }
        }
    }
    var adjustmentIndex = 0
    private var drag: PhotoAdjustmentDrag?
    #if DEBUG && targetEnvironment(simulator)
    var listPinned = UserDefaults.standard.bool(forKey: "EmulsionAdjustmentList")
    #else
    var listPinned = false
    #endif
    var choosingAdjustment: Bool { listPinned || drag?.vertical == true }
    var tuningAdjustment: Bool { drag?.vertical == false || movingRuler }
    var movingRuler = false

    func chooseAdjustment(_ option: PhotoAdjustment) {
        guard let index = adjustments.firstIndex(of: option) else { return }
        adjustmentIndex = index
        listPinned = false
    }

    var adjustments: [PhotoAdjustment] {
        switch tool {
        case .light: [.exposure, .contrast, .highlights, .shadows, .whites, .blacks]
        case .colour: [.warmth, .tint, .vibrance, .saturation]
        default: []
        }
    }
    var adjustment: PhotoAdjustment? {
        adjustments.indices.contains(adjustmentIndex) ? adjustments[adjustmentIndex] : nil
    }
    var adjustmentLimit: Double { adjustment == .exposure ? 2 : 1 }
    var adjustmentStep: Double { adjustment == .exposure ? 0.1 : 0.01 }
    func value(for option: PhotoAdjustment) -> Double {
        if let key = option.key { return recipe.edit[keyPath: key] }
        return option == .exposure ? recipe.exposureEV : recipe.warmth
    }

    func formattedValue(for option: PhotoAdjustment) -> String {
        let v = value(for: option)
        return option == .exposure ? String(format: "%+.1f EV", v) : String(format: "%+.0f", v * 100)
    }

    var adjustmentValue: Double {
        guard let adjustment else { return 0 }
        return value(for: adjustment)
    }
    var adjustmentText: String {
        guard let adjustment else { return "" }
        return formattedValue(for: adjustment)
    }

    func adjust(_ value: Double) {
        guard let adjustment, !isSaving, abs(value - adjustmentValue) > 0.0001 else { return }
        if let key = adjustment.key { setEdit { $0[keyPath: key] = value } }
        else if adjustment == .exposure { setExposure(value) }
        else { recipe.warmth = value; requestPreview() }
    }

    func dragAdjustment(_ delta: CGPoint?, width: CGFloat) {
        guard let delta, adjustment != nil, !isSaving else { drag = nil; return }
        if drag == nil {
            listPinned = false
            drag = PhotoAdjustmentDrag(vertical: abs(delta.y) > abs(delta.x),
                                       initialIndex: adjustmentIndex, initialValue: adjustmentValue)
        }
        guard let drag else { return }
        if drag.vertical {
            adjustmentIndex = drag.index(distance: delta.y, count: adjustments.count)
        } else {
            adjust(drag.value(distance: delta.x, width: width, limit: adjustmentLimit, step: adjustmentStep))
        }
    }

    /// The preview shows the whole (uncropped) picture: what the crop frame is drawn over.
    private(set) var previewIsUncropped = false

    /// Changes the editor settings and re-previews.
    func setEdit(_ change: (inout PhotoEdit) -> Void) {
        change(&recipe.edit)
        requestPreview()
    }

    /// The crop frame moved. No re-render: the crop tool's preview is the whole picture.
    func setCrop(_ rect: CGRect) {
        let full = rect.minX < 0.001 && rect.minY < 0.001 && rect.width > 0.999 && rect.height > 0.999
        recipe.edit.crop = full ? nil : rect
    }

    var cropAspectChoice: CropAspect {
        guard let ratio = recipe.edit.cropAspect else { return .free }
        if let size = uncroppedSize, abs(ratio - size.width / size.height) < 0.001 { return .original }
        return CropAspect.allCases.first { $0.ratio.map { abs($0 - ratio) < 0.001 } ?? false } ?? .free
    }

    private var uncroppedSize: CGSize? {
        guard previewIsUncropped, let preview else { return nil }
        return CGSize(width: preview.width, height: preview.height)
    }

    /// Locks the crop to an aspect: the largest frame of that shape, centred.
    func setAspect(_ aspect: CropAspect) {
        guard let size = uncroppedSize else { return }
        let ratio: Double? = aspect == .original ? size.width / size.height : aspect.ratio
        recipe.edit.cropAspect = ratio
        guard let ratio else { return }
        let normalised = ratio * size.height / size.width     // width ÷ height in 0–1 units
        let w = normalised >= 1 ? 1 : normalised, h = normalised >= 1 ? 1 / normalised : 1
        setCrop(CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h))
    }

    /// A quarter turn clockwise; the crop starts again (its shape no longer fits).
    func rotate() {
        recipe.edit.quarterTurns = (recipe.edit.quarterTurns + 1) % 4
        recipe.edit.crop = nil
        recipe.edit.cropAspect = nil
        requestPreview(immediately: true)
    }

    func flip() {
        recipe.edit.flipped.toggle()
        if let c = recipe.edit.crop { recipe.edit.crop = CGRect(x: 1 - c.maxX, y: c.minY, width: c.width, height: c.height) }
        requestPreview(immediately: true)
    }

    func isChanged(_ tool: EditTool) -> Bool {
        let e = recipe.edit
        return switch tool {
        case .film: recipe.film != saved.film
        case .crop: e.hasGeometry
        case .light: e.hasLight || recipe.exposureEV != 0
        case .colour: e.hasColour || recipe.warmth != 0
        case .effects: e.hasEffects || recipe.look.grain != 1 || recipe.look.halation != 1
        case .lab: recipe.look.printExposureEV != 0 || recipe.look.yellowCC != 0 || recipe.look.magentaCC != 0
            || recipe.look.couplers != 1
        }
    }

    /// Puts one tool's settings back to neutral.
    func reset(_ tool: EditTool) {
        let n = PhotoEdit.neutral
        switch tool {
        case .film: return
        case .lab:
            recipe.look.printExposureEV = 0
            recipe.look.yellowCC = 0
            recipe.look.magentaCC = 0
            recipe.look.couplers = 1
        case .crop:
            recipe.edit.quarterTurns = 0; recipe.edit.flipped = false; recipe.edit.straighten = 0
            recipe.edit.crop = nil; recipe.edit.cropAspect = nil
        case .light:
            recipe.exposureEV = 0
            recipe.edit.contrast = n.contrast; recipe.edit.highlights = n.highlights; recipe.edit.shadows = n.shadows
            recipe.edit.whites = n.whites; recipe.edit.blacks = n.blacks
        case .colour:
            recipe.warmth = 0
            recipe.edit.tint = 0; recipe.edit.saturation = 0; recipe.edit.vibrance = 0; recipe.edit.mixer = HueMixer()
        case .effects:
            recipe.look.grain = 1; recipe.look.halation = 1
            recipe.edit.fade = 0; recipe.edit.vignette = 0; recipe.edit.clarity = 0; recipe.edit.sharpness = 0
            recipe.edit.lightLeak = 0; recipe.edit.border = .none
        }
        requestPreview(immediately: true)
    }

    func loadTitle() async {
        title = await FrameScores.shared.cached([shot.id])[shot.id]?.title
    }

    func suggestFilms() async {
        guard !isSuggesting else { return }
        isSuggesting = true
        defer { isSuggesting = false }
        do {
            guard let photo = try await developer.neutralPreview(exposureEV: recipe.exposureEV) ?? preview else { return }
            suggestions = try await FilmIntelligence.suggestFilms(for: photo, catalogue: catalogue)
        } catch {
            message = "Suggestions unavailable. Choose a film from All films."
        }
    }

    func explainLab() async {
        guard let stock, !isExplaining else { return }
        isExplaining = true
        defer { isExplaining = false }
        do {
            labExplanation = try await FilmIntelligence.explainLab(
                stock: stock, look: recipe.look, defaults: FilmLookDefaults.look(for: stock.id),
                autoExposure: recipe.autoExposure, exposureEV: recipe.exposureEV, warmth: recipe.warmth)
        } catch {
            labExplanation = "Explanation unavailable. Try again later."
        }
    }

    func noteDefaultSaved() { message = "Default look saved for \(stock?.name ?? "this film")" }

    func revert() {
        recipe = saved
        requestPreview(immediately: true)
    }

    /// Debounced: rapid slider moves render only the last value.
    func requestPreview(immediately: Bool = false) {
        renderTask?.cancel()
        labExplanation = nil
        renderTask = Task {
            if !immediately { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled, let stock else { return }
            isRendering = true
            defer { isRendering = false }
            let uncropped = tool == .crop
            do {
                let result = try await developer.preview(shot.source, stock: stock,
                                                         settings: recipe.settings(grainSeed: grainSeed),
                                                         withNegative: wantsNegative, uncropped: uncropped)
                guard !Task.isCancelled else { return }
                preview = result.image
                previewIsUncropped = uncropped
                negative = result.negative
                neutral = nil
                isSpectral = result.engine == "spectral"
                renderedFilm = stock.id
                info = String(format: "%@ · %@%@", stock.name, result.engine,
                              recipe.autoExposure ? String(format: " · Lab %+.1f EV", result.meterEV) : "")
                message = nil
            } catch {
                guard !Task.isCancelled else { return }
                print("Preview failed:", error)
                message = "Couldn’t preview this edit. Try another film."
            }
        }
    }

    /// Full-resolution render over the shot's JPEG, and the recipe beside it.
    @discardableResult
    func save() async -> Bool {
        guard let stock, !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        let snapshot = recipe
        do {
            let result = try await developer.develop(shot.source, stock: stock, settings: snapshot.settings(grainSeed: grainSeed))
            guard snapshot == recipe, !Task.isCancelled else {
                message = "The edit changed. Save again."
                return false
            }
            var edited = snapshot
            edited.editedAt = .now
            try EditFiles.save(result.jpeg, jpeg: shot.jpeg) { try shot.save(edited) }
            saved = edited
            recipe = edited
            didSave()
            message = "Saved here"
            return true
        } catch {
            print("Local save failed:", error)
            message = "Couldn’t save changes. Check storage and try again."
            return false
        }
    }

    func saveToPhotos() async {
        guard !isSaving else { return }
        guard await EditFiles.canExport(needsSave: isDirty, save: { await self.save() },
                                        isCurrent: { !self.isDirty && self.shot.isDeveloped }) else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await PhotoLibrary.add(jpeg: shot.jpeg, capturedAt: recipe.capturedAt)
            message = "Saved to Photos"
        } catch {
            print("Photos export failed:", error)
            message = "Saved here. Check Photos access and try exporting again."
        }
    }

    struct ExportOutput: Sendable {
        let url: URL
        let width: Int
        let height: Int
        let byteCount: Int
        let utTypeIdentifier: String
    }

    /// True if the underlying negative is a DNG RAW file.
    var hasDNG: Bool { shot.dng.pathExtension.lowercased() == "dng" }

    /// Concise recipe summary written into TIFF/EXIF/IPTC metadata when enabled.
    var recipeSummaryText: String {
        var parts: [String] = []
        if abs(recipe.exposureEV) >= 0.05 { parts.append(String(format: "EV %+.1f", recipe.exposureEV)) }
        if abs(recipe.warmth) >= 0.01 { parts.append(String(format: "Warmth %+.0f", recipe.warmth * 100)) }
        if abs(recipe.look.grain - 1.0) >= 0.02 { parts.append(String(format: "Grain %.2f×", recipe.look.grain)) }
        if abs(recipe.look.halation - 1.0) >= 0.02 { parts.append(String(format: "Halation %.2f×", recipe.look.halation)) }
        if parts.isEmpty { parts.append(isSpectral ? "Spectral" : "LUT") }
        return parts.joined(separator: " · ")
    }

    /// Full export pipeline: renders genuine 16-bit Display P3 TIFF or JPEG straight from the GPU
    /// film pipeline at the requested resolution with optional EXIF/film-recipe metadata, or hands
    /// back the original negative file when exporting RAW.
    func exportFile(
        format: ExportImageFormat?,
        maxLongEdge: CGFloat?,
        includeMetadata: Bool
    ) async -> ExportOutput? {
        guard let format else {
            let url = shot.dng
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            let utType = UTType(filenameExtension: url.pathExtension)?.identifier ?? "com.adobe.raw-image"
            var w = preview?.width ?? 0, h = preview?.height ?? 0
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                if let pw = props[kCGImagePropertyPixelWidth] as? Int { w = pw }
                if let ph = props[kCGImagePropertyPixelHeight] as? Int { h = ph }
            }
            return ExportOutput(url: url, width: w, height: h, byteCount: size, utTypeIdentifier: utType)
        }
        guard let stock else { return nil }
        let meta: ExportMetadata? = includeMetadata
            ? ExportMetadata(
                stockName: stock.name,
                recipeSummary: recipeSummaryText,
                capturedAt: recipe.capturedAt,
                sourceURL: shot.dng
            )
            : nil
        do {
            let rendered = try await developer.export(
                shot.source,
                stock: stock,
                settings: recipe.settings(grainSeed: grainSeed),
                format: format,
                maxLongEdge: maxLongEdge,
                metadata: meta
            )
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(shot.id)_\(format.rawValue)_\(Int(Date.now.timeIntervalSince1970))")
                .appendingPathExtension(rendered.fileExtension)
            try rendered.data.write(to: url, options: .atomic)
            return ExportOutput(
                url: url,
                width: rendered.width,
                height: rendered.height,
                byteCount: rendered.data.count,
                utTypeIdentifier: rendered.utTypeIdentifier
            )
        } catch {
            message = "Export failed: \(error.localizedDescription)"
            return nil
        }
    }

    func setComparing(_ on: Bool) {
        isComparing = on
        guard on, neutral == nil else { return }
        Task { neutral = try? await developer.neutralPreview(exposureEV: recipe.exposureEV) }
    }

    func neutralFrame() async -> CameraFrameSnapshot? {
        try? await developer.neutralPreviewFrame(exposureEV: recipe.exposureEV)
    }

    func release() {
        renderTask?.cancel()
        Task { [developer] in await developer.releasePreview() }
    }
}

enum PhotoLibrary {
    enum Failure: LocalizedError {
        case denied
        var errorDescription: String? { "Photos access is off. Allow adding photos in Settings › Emulsion." }
    }

    /// Adds a JPEG, 16-bit TIFF, or DNG RAW file as a new photo dated when it was shot.
    static func add(jpeg: URL, capturedAt: Date, uniformTypeIdentifier: String? = nil) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw Failure.denied }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = capturedAt
            let options = PHAssetResourceCreationOptions()
            if let uniformTypeIdentifier {
                options.uniformTypeIdentifier = uniformTypeIdentifier
            }
            options.originalFilename = jpeg.lastPathComponent
            request.addResource(with: .photo, fileURL: jpeg, options: options)
        }
    }
}
