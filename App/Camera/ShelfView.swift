import SwiftUI

/// The Shelf: all 72 film stocks with live GPU (or still photo) previews, search + Apple
/// Intelligence mood search, category filter chips, inline Load / + Bag controls, and film metrics.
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
    /// Add a film into the bag in place of an existing roll.
    var onAddToBag: ((Stock, String) -> Void)? = nil
    let onChoose: (Stock) -> Void

    @State private var query = ""
    @State private var group: String?
    /// Only the films that run the spectral engine.
    @State private var spectralOnly = false
    /// Search by mood (Apple Intelligence): films ranked for the query, when it was asked for.
    @State private var mood: (query: String, ids: [String])?
    @State private var moodBusy = false
    @State private var moodError: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var matches: [Stock] {
        var q = query.trimmingCharacters(in: .whitespaces)
        if mood?.query == q { q = "" }
        return catalogue.stocks.filter {
            (group == nil || $0.group == group) && (!spectralOnly || $0.isSpectral)
                && (q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) || $0.group.localizedCaseInsensitiveContains(q)
                    || ($0.tagline?.localizedCaseInsensitiveContains(q) ?? false))
        }
    }

    private var ordered: [Stock] {
        let hits = (mood?.ids ?? []).compactMap(catalogue.stock)
        return hits + catalogue.groups.flatMap { g in matches.filter { $0.group == g && !(mood?.ids.contains($0.id) ?? false) } }
    }

    private var gridColumns: [GridItem] {
        horizontalSizeClass == .regular
            ? [GridItem(.flexible(), spacing: Em.space3), GridItem(.flexible(), spacing: Em.space3)]
            : [GridItem(.flexible())]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Em.space3) {
                    header
                    searchField
                    moodRow
                    groupChips
                    engineNote
                    moodSection

                    ForEach(catalogue.groups, id: \.self) { g in
                        let stocks = matches.filter { $0.group == g }
                        if !stocks.isEmpty {
                            HStack(spacing: Em.space2) {
                                Circle().fill(Em.groupDot(g)).frame(width: 8, height: 8)
                                Text(g).font(Em.headline)
                                Spacer()
                                Text("\(stocks.count)").emEdge(Em.inkMuted)
                            }
                            .padding(.top, Em.space2)
                            .accessibilityAddTraits(.isHeader)

                            LazyVGrid(columns: gridColumns, spacing: Em.space3) {
                                ForEach(stocks) { card($0) }
                            }
                        }
                    }

                    if matches.isEmpty && mood?.query != query {
                        Text("No films match “\(query)”.")
                            .font(Em.callout)
                            .foregroundStyle(Em.inkMuted)
                            .padding(.top, Em.space4)
                    }
                }
                .padding(.horizontal, Em.space4)
                .padding(.bottom, Em.space8)
            }
            .background(Em.bg)
            .foregroundStyle(Em.ink)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar(embedded ? .hidden : .automatic, for: .navigationBar)
        }
        .task(id: "\(query)|\(group ?? "")|\(spectralOnly)|\(mood?.ids.joined() ?? "")") {
            if live == nil { await previews.run(ordered) }
        }
    }

    // MARK: Header & Search

    private var header: some View {
        HStack(alignment: .center, spacing: Em.space2) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Shelf").font(Em.display)
                Text("\(catalogue.stocks.count) Film Stocks").emEdge(Em.inkMuted)
            }
            Spacer()
            HStack(spacing: Em.space1) {
                Image(systemName: "film")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Em.amber)
                Text("BAG \(bagIDs.count)/5")
                    .emEdge(Em.ink)
            }
            .padding(.horizontal, Em.space3)
            .padding(.vertical, 6)
            .background(Em.surface, in: .capsule)
            .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
        }
        .padding(.top, embedded ? Em.space2 : 0)
    }

    private var searchField: some View {
        HStack(spacing: Em.space2) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Em.inkMuted)
            TextField(
                FilmIntelligence.isAvailable ? "Search films, or describe a look" : "Search \(catalogue.stocks.count) films",
                text: $query
            )
            .font(Em.body)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .onSubmit { findByMood() }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Em.inkMuted)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Em.space4)
        .frame(minHeight: Em.tapMin)
        .background(Em.surfaceLow, in: .capsule)
        .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
    }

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
                .overlay(Capsule().strokeBorder(Em.amber.opacity(0.45), lineWidth: 1))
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
                Text("Feels like “\(mood.query)”").font(Em.headline).lineLimit(1)
            }
            .padding(.top, Em.space2)
            .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: gridColumns, spacing: Em.space3) {
                ForEach(stocks) { card($0) }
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
                moodError = "Couldn't search by mood: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Filter Chips

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Em.space2) {
                filterChip("All", on: group == nil && !spectralOnly) {
                    group = nil; spectralOnly = false
                }
                Button { spectralOnly.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "rainbow").symbolRenderingMode(.multicolor).font(.system(size: 11, weight: .bold))
                        Text("Spectral").font(Em.labelSm.weight(.semibold))
                    }
                    .padding(.horizontal, Em.space3)
                    .frame(minHeight: 34)
                    .foregroundStyle(spectralOnly ? Em.onAmber : Em.ink)
                    .background(spectralOnly ? Em.amber : Em.surface, in: .capsule)
                    .overlay(Capsule().strokeBorder(spectralOnly ? Em.amber : Em.line, lineWidth: 1))
                }
                .buttonStyle(TactileScaleStyle())
                .accessibilityLabel("Spectral films only")
                .accessibilityAddTraits(spectralOnly ? .isSelected : [])

                ForEach(catalogue.groups, id: \.self) { g in
                    filterChip(g, on: group == g) { group = group == g ? nil : g }
                }
            }
        }
        .scrollClipDisabled()
    }

    private func filterChip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Em.labelSm.weight(.semibold))
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 34)
                .foregroundStyle(on ? Em.onAmber : Em.ink)
                .background(on ? Em.amber : Em.surface, in: .capsule)
                .overlay(Capsule().strokeBorder(on ? Em.amber : Em.line, lineWidth: 1))
        }
        .buttonStyle(TactileScaleStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private var engineNote: some View {
        if spectralOnly {
            let count = catalogue.stocks.filter(\.isSpectral).count
            Text("\(count) films run the full physical spectral engine with real grain, halation, and DIR couplers. The other \(catalogue.stocks.count - count) use calibrated ACEScct colour profiles.")
                .font(Em.callout)
                .foregroundStyle(Em.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Stock Card

    private func card(_ stock: Stock) -> some View {
        let loaded = stock.id == current
        let inBag = bagIDs.contains(stock.id)

        return VStack(alignment: .leading, spacing: 0) {
            // Live / preview banner
            Button { onChoose(stock) } label: {
                ZStack {
                    Group {
                        if let live {
                            LiveTile(hub: live, stock: stock)
                        } else if let image = previews.images[stock.id] {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        } else {
                            Em.surfaceLowest
                        }
                    }
                    .frame(height: 132)
                    .frame(maxWidth: .infinity)
                    .clipped()

                    // Top-left format / ISO badge & spectral mark
                    VStack {
                        HStack(spacing: Em.space1) {
                            Text(stockBadgeCode(stock))
                                .emEdge(Em.shutterWhite)
                                .padding(.horizontal, Em.space2)
                                .padding(.vertical, 3)
                                .background(Em.surfaceLowest.opacity(0.85), in: .rect(cornerRadius: Em.radiusSm))
                            if stock.isSpectral {
                                SpectralMark()
                            }
                            Spacer()
                            if loaded {
                                statusPill("Loaded", filled: true)
                            } else if inBag {
                                statusPill("In Bag", filled: false)
                            } else if stock.isApproximate {
                                statusPill("Approx", filled: false)
                            }
                        }
                        Spacer()
                    }
                    .padding(Em.space2)
                }
            }
            .buttonStyle(.plain)

            // Card details + inline action
            VStack(alignment: .leading, spacing: Em.space2) {
                HStack(alignment: .top, spacing: Em.space2) {
                    Button { onChoose(stock) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stock.shortName)
                                .font(Em.headline)
                                .foregroundStyle(Em.ink)
                                .lineLimit(1)
                            Text(stock.tagline ?? stock.subtitle)
                                .font(Em.body)
                                .foregroundStyle(Em.inkMuted)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)

                    actionControl(for: stock, loaded: loaded, inBag: inBag)
                }

                // Bottom metrics row
                if let s = stock.scales {
                    Em.line.opacity(0.5).frame(height: 1)
                    HStack(spacing: Em.space4) {
                        if stock.channel == "bw" {
                            Text("Mono B&W").emEdge(Em.inkMuted)
                        } else {
                            Text("Warmth \(s.warmth)/3").emEdge(Em.inkMuted)
                        }
                        Text("Contrast \(s.contrast)/3").emEdge(Em.inkMuted)
                        Text("Grain \(s.grain)/3").emEdge(Em.inkMuted)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(Em.space3)
        }
        .background(Em.surface)
        .clipShape(.rect(cornerRadius: Em.radiusLg))
        .overlay(
            RoundedRectangle(cornerRadius: Em.radiusLg)
                .strokeBorder(loaded ? Em.amber : Em.line, lineWidth: loaded ? 1.5 : 1)
        )
        .contextMenu {
            if let onAddToBag, !inBag {
                Section("Add to bag in place of") {
                    ForEach(bagIDs, id: \.self) { id in
                        Button(catalogue.stock(id)?.name ?? id) { onAddToBag(stock, id) }
                    }
                }
            }
            Button("Load \(stock.name)", systemImage: "camera") { onChoose(stock) }
        }
    }

    @ViewBuilder
    private func actionControl(for stock: Stock, loaded: Bool, inBag: Bool) -> some View {
        if loaded {
            Text("Active")
                .font(Em.labelSm.weight(.semibold))
                .foregroundStyle(Em.amber)
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 32)
                .background(Em.surfaceHighest, in: .capsule)
        } else if inBag || onAddToBag == nil {
            Button("Load") { onChoose(stock) }
                .font(Em.labelSm.weight(.semibold))
                .foregroundStyle(Em.ink)
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 32)
                .background(Em.surfaceRaised, in: .capsule)
                .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
                .buttonStyle(TactileScaleStyle())
        } else if let onAddToBag {
            Menu {
                Button("Load now", systemImage: "camera") { onChoose(stock) }
                Section("Swap into bag for") {
                    ForEach(bagIDs, id: \.self) { id in
                        Button(catalogue.stock(id)?.shortName ?? id) { onAddToBag(stock, id) }
                    }
                }
            } label: {
                Text("+ Bag")
                    .font(Em.labelSm.weight(.semibold))
                    .foregroundStyle(Em.ink)
                    .padding(.horizontal, Em.space3)
                    .frame(minHeight: 32)
                    .background(Em.surfaceRaised, in: .capsule)
                    .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
            }
        }
    }

    private func statusPill(_ text: String, filled: Bool) -> some View {
        Text(text)
            .emEdge(filled ? Em.onAmber : Em.ink)
            .padding(.horizontal, Em.space2)
            .padding(.vertical, 4)
            .background(filled ? Em.amber : Em.surfaceHighest, in: .capsule)
    }

    private func stockBadgeCode(_ stock: Stock) -> String {
        if let digits = stock.name.split(separator: " ").first(where: { $0.first?.isNumber == true }) {
            return "ISO \(digits)"
        }
        if stock.channel == "bw" { return "B&W" }
        return stock.scanFilm ? "SLIDE" : "35MM"
    }
}
