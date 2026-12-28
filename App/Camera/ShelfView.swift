import SwiftUI

/// Full-screen catalogue on camera, or a picker for the current photo in Develop.
struct ShelfView: View {
    let catalogue: FilmCatalogue
    let bagIDs: [String]
    let current: String?
    let previews: ShelfPreviews
    /// Live camera tiles drawn on the GPU (the Shelf tab). Without it, tiles show `previews`'
    /// images (the Develop screen's still photo).
    var live: LiveTiles? = nil
    /// Shown as a tab (no Done button) rather than a sheet.
    var embedded = false
    var onOpenCamera: (() -> Void)? = nil
    /// Long-press › "Add to bag in place of …": swap a film into the bag.
    var onAddToBag: ((Stock, String) -> Void)? = nil
    let onChoose: (Stock) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    @State private var query = ""
    @State private var group: String?
    /// Only the films that run the spectral engine.
    @State private var spectralOnly = false
    /// Search by mood (Apple Intelligence): films ranked for the query, when it was asked for.
    @State private var mood: (query: String, ids: [String])?
    @State private var moodBusy = false
    @State private var moodError: String?
    @Environment(\.dismiss) private var dismiss

    private var matches: [Stock] {
        var q = query.trimmingCharacters(in: .whitespaces)
        if mood?.query == q { q = "" }   // the mood section answers the query; the shelf stays whole below
        return catalogue.stocks.filter {
            (group == nil || $0.group == group) && (!spectralOnly || $0.isSpectral)
                && (q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) || $0.group.localizedCaseInsensitiveContains(q)
                    || ($0.tagline?.localizedCaseInsensitiveContains(q) ?? false))
        }
    }

    /// Shelf order: by group. Tiles render (and their LUTs load) in this order.
    private var ordered: [Stock] {
        let hits = (mood?.ids ?? []).compactMap(catalogue.stock)
        return hits + catalogue.groups.flatMap { g in matches.filter { $0.group == g && !(mood?.ids.contains($0.id) ?? false) } }
    }

    /// Even column counts (2 compact, 4 regular) so tiles divide cleanly across iPhone Duo's fold.
    private var gridColumns: [GridItem] {
        let count = typeSize.isAccessibilitySize ? 1 : (horizontalSizeClass == .regular ? 4 : 2)
        return Array(repeating: GridItem(.flexible(), spacing: Em.space2), count: count)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Em.space3) {
                    if !embedded { header }
                    searchField
                    moodRow
                    groupChips
                    engineNote
                    moodSection
                    ForEach(catalogue.groups, id: \.self) { g in
                        let stocks = matches.filter { $0.group == g }
                        if !stocks.isEmpty {
                            HStack(spacing: Em.space2) {
                                Circle().fill(Em.groupDot(g)).frame(width: 10, height: 10)
                                Text(g).font(.headline)
                            }
                            .padding(.top, Em.space2)
                            .accessibilityAddTraits(.isHeader)
                            LazyVGrid(columns: gridColumns, spacing: Em.space2) {
                                ForEach(stocks) { tile($0) }
                            }
                        }
                    }
                    if matches.isEmpty && mood?.query != query {
                        Text("No films are named “\(query)”.").font(Em.callout).foregroundStyle(Em.inkMuted)
                    }
                }
                .padding(.horizontal, Em.space4)
                .padding(.bottom, Em.space8)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let current, let film = catalogue.stock(current) {
                    Label("\(embedded ? "Loaded" : "Selected") · \(film.name)", systemImage: "checkmark.circle.fill")
                        .font(Em.label).foregroundStyle(Em.amberInk).padding(Em.space2)
                        .frame(maxWidth: .infinity).background(embedded ? Color.black : Em.bg)
                }
            }
            .background(embedded ? Color.black : Em.bg)
            .foregroundStyle(Em.ink)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                } else if toolbarVerticalEdge != nil, let onOpenCamera {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: onOpenCamera) { Label("Camera", systemImage: "chevron.down") }
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            // On iPhone Duo, show the native bar so Back to Camera sits in the 84 pt vertical bar.
            .toolbar(embedded && toolbarVerticalEdge == nil ? .hidden : .automatic, for: .navigationBar)
        }
        // Live while open; restarts when the filter changes so matching tiles render first.
        .task(id: "\(query)|\(group ?? "")|\(spectralOnly)|\(mood?.ids.joined() ?? "")") {
            if live == nil { await previews.run(ordered) }
        }
    }

    /// One line: the title and the bag count. (The tagline lives in the search field's prompt.)
    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Films").font(Em.title)
            Spacer()
            if embedded { Text("Bag \(bagIDs.count)/5").emEdge() }
        }
        .padding(.top, embedded ? Em.space2 : 0)
    }

    private var searchField: some View {
        HStack(spacing: Em.space2) {
            Image(systemName: "magnifyingglass").foregroundStyle(Em.inkMuted)
            TextField(typeSize.isAccessibilitySize ? "Search films" : FilmIntelligence.isAvailable ? "Search films, or describe a look" : "Search \(catalogue.stocks.count) films",
                      text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { findByMood() }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Em.inkMuted) }
                    .frame(minWidth: Em.tapMin, minHeight: Em.tapMin)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Em.space4)
        .frame(minHeight: Em.tapMin + 4)
        .background(Em.surfaceRaised, in: .capsule)
        .overlay(Capsule().strokeBorder(Em.lineStrong, lineWidth: 1))
    }

    /// "Find films that feel like …": offered once the query reads like a description.
    @ViewBuilder private var moodRow: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        if FilmIntelligence.isAvailable, !q.isEmpty, mood?.query != q {
            Button { findByMood() } label: {
                HStack(spacing: Em.space2) {
                    if moodBusy { ProgressView().tint(Em.amberInk) } else { Image(systemName: "sparkles") }
                    Text("Find films that feel like “\(q)”").font(Em.label).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Em.amberInk)
                .padding(.horizontal, Em.space4)
                .frame(minHeight: Em.tapMin)
                .background(Em.amberSoft, in: .capsule)
            }
            .buttonStyle(.plain)
            .disabled(moodBusy)
        }
        if let moodError { Text(moodError).font(Em.callout).foregroundStyle(Em.danger) }
    }

    @ViewBuilder private var moodSection: some View {
        if let mood, mood.query == query.trimmingCharacters(in: .whitespaces) {
            let stocks = mood.ids.compactMap(catalogue.stock)
            HStack(spacing: Em.space2) {
                Image(systemName: "sparkles").foregroundStyle(Em.amber)
                Text("Feels like “\(mood.query)”").font(Em.title).lineLimit(1)
            }
            .padding(.top, Em.space2)
            .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: gridColumns, spacing: Em.space2) {
                ForEach(stocks) { tile($0) }
            }
        }
    }

    private func findByMood() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard FilmIntelligence.isAvailable, !q.isEmpty, !moodBusy else { return }
        moodBusy = true
        moodError = nil
        Task {
            defer { moodBusy = false }
            do {
                let ids = try await FilmIntelligence.search(q, catalogue: catalogue)
                mood = (q, ids)
            } catch {
                moodError = "Mood search unavailable. Search by film name instead."
            }
        }
    }

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Em.space2) {
                chip("All", on: group == nil && !spectralOnly) { group = nil; spectralOnly = false }
                Button { spectralOnly.toggle() } label: {
                    HStack(spacing: Em.space2) {
                        Image(systemName: "rainbow").symbolRenderingMode(.multicolor).font(.system(size: 12, weight: .bold))
                        Text("Spectral").font(Em.label)
                    }
                    .padding(.horizontal, Em.space2)
                    .frame(minHeight: Em.tapMin)
                    .foregroundStyle(spectralOnly ? Em.amberInk : Em.inkMuted)
                    .overlay(alignment: .bottom) { if spectralOnly { Rectangle().fill(Em.amber).frame(height: 2) } }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Spectral films only")
                .accessibilityAddTraits(spectralOnly ? .isSelected : [])
                ForEach(catalogue.groups, id: \.self) { g in
                    chip(g, on: group == g) { group = group == g ? nil : g }
                }
            }
        }
        .clipped()
        .contentShape(.rect)
    }

    /// What the Spectral label means; shown while the shelf is filtered to those films.
    @ViewBuilder private var engineNote: some View {
        if spectralOnly {
            let count = catalogue.stocks.filter(\.isSpectral).count
            Text("\(count) films run the spectral engine: a full simulation of the negative and its print, with real grain, halation and couplers. The other \(catalogue.stocks.count - count) use a colour profile, with grain and halation approximated.")
                .font(Em.callout).foregroundStyle(Em.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Em.space2) {
                Text(title).font(Em.label)
            }
            .padding(.horizontal, Em.space2)
            .frame(minWidth: Em.tapMin, minHeight: Em.tapMin)
            .foregroundStyle(on ? Em.amberInk : Em.inkMuted)
            .overlay(alignment: .bottom) { if on { Rectangle().fill(Em.amber).frame(height: 2) } }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func tile(_ stock: Stock) -> some View {
        let loaded = stock.id == current
        let inBag = bagIDs.contains(stock.id)
        return Button { onChoose(stock) } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let live {
                            LiveTile(hub: live, stock: stock)
                        } else if let image = previews.images[stock.id] {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        } else {
                            Em.surfaceRaised
                        }
                    }
                    .frame(height: typeSize.isAccessibilitySize ? 156 : 172)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .overlay(alignment: .bottomLeading) {
                        if stock.isSpectral { SpectralMark().padding(Em.space2) }
                    }

                    HStack(spacing: Em.space1) {
                        if stock.isApproximate && !typeSize.isAccessibilitySize { badge("Approx", fill: .black.opacity(0.8), text: .white) }
                        if loaded { badge(embedded ? "Loaded" : "Selected", fill: Em.amber, text: Em.onAmber) }
                        else if embedded && inBag { badge("In bag", fill: .black.opacity(0.8), text: .white) }
                    }
                    .padding(Em.space2)
                }
                VStack(alignment: .leading, spacing: Em.space1) {
                    Text(stock.name).font(.subheadline.weight(.medium)).foregroundStyle(loaded ? Em.amberInk : Em.ink).fixedSize(horizontal: false, vertical: true)
                    Text(stock.tagline ?? stock.subtitle)
                        .font(Em.callout).foregroundStyle(Em.inkMuted)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                }
                .padding(.vertical, 8)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let onAddToBag, !inBag {
                Section("Add to bag in place of") {
                    ForEach(bagIDs, id: \.self) { id in
                        Button("Replace \(catalogue.stock(id)?.name ?? id)\(id == current ? " and load" : "")") { onAddToBag(stock, id) }
                    }
                }
            }
            if let s = stock.scales {
                Section("Film details") {
                    Text("Warmth \(s.warmth)/3 · Contrast \(s.contrast)/3 · Grain \(s.grain)/3")
                }
            }
            Button(embedded ? "Load \(stock.name)" : "Apply to photo", systemImage: "camera") { onChoose(stock) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(stock.name). \(stock.tagline ?? stock.subtitle)")
        .accessibilityValue([loaded ? (embedded ? "Loaded" : "Selected") : (embedded ? (inBag ? "In bag" : "Available") : nil), stock.isApproximate ? "approximate profile" : nil,
                             stock.isSpectral ? "spectral engine" : nil,
                             stock.scales.map { "warmth \($0.warmth) of 3, contrast \($0.contrast) of 3, grain \($0.grain) of 3" }]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(embedded ? (inBag ? "Load film" : "Choose a slot") : "Apply to photo")
    }

    private func badge(_ text: String, fill: Color, text color: Color) -> some View {
        Text(text).emEdge(color).padding(.horizontal, Em.space2).padding(.vertical, 4).background(fill, in: .capsule)
    }
}
