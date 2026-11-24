import SwiftUI

/// The film shelf: every stock in the catalogue as a live tile of your own scene,
/// grouped and searchable. Choosing one loads it in place of the current roll
/// (or selects it if it's already in the bag).
struct ShelfView: View {
    let catalogue: FilmCatalogue
    let bagIDs: [String]
    let current: String?
    let previews: ShelfPreviews
    let onChoose: (Stock) -> Void

    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var matches: [Stock] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return catalogue.stocks }
        return catalogue.stocks.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.group.localizedCaseInsensitiveContains(q)
        }
    }

    /// Shelf order: by group, then as listed. Tiles render (and their LUTs load) in this order.
    private var ordered: [Stock] {
        FilmCatalogue.groups.flatMap { group in matches.filter { $0.group == group } }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 16,
                          pinnedViews: [.sectionHeaders]) {
                    ForEach(FilmCatalogue.groups, id: \.self) { group in
                        let stocks = matches.filter { $0.group == group }
                        if !stocks.isEmpty {
                            Section {
                                ForEach(stocks) { stock in tile(stock) }
                            } header: {
                                Text("\(group)  \(stocks.count)")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 6)
                                    .background(.background)
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
            .searchable(text: $query, prompt: "Search \(catalogue.stocks.count) films")
            .navigationTitle("Film shelf")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
        // Live while open; cancelled (and the GPU work stops) when the shelf closes.
        // Restarts when the search changes so matching tiles render first.
        .task(id: query) { await previews.run(ordered) }
    }

    private func tile(_ stock: Stock) -> some View {
        let inBag = bagIDs.contains(stock.id)
        return Button { onChoose(stock) } label: {
            VStack(alignment: .leading, spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let image = previews.images[stock.id] {
                            Image(decorative: image, scale: 1).resizable()
                        } else {
                            Rectangle().fill(.quaternary)
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay {
                        if stock.id == current {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 3)
                        }
                    }

                    if inBag {
                        Image(systemName: stock.id == current ? "camera.fill" : "checkmark")
                            .font(.caption2.weight(.bold))
                            .padding(5)
                            .background(.ultraThinMaterial, in: .circle)
                            .padding(5)
                    }
                }
                HStack(spacing: 4) {
                    Text(stock.shortName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if stock.isApproximate {
                        Text("approx.")
                            .font(.system(size: 9))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.orange.opacity(0.2), in: .capsule)
                            .foregroundStyle(.orange)
                    }
                }
                Text(stock.scanFilm ? "Slide" : FilmCatalogue.paperName(stock.paper))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(stock.name), \(stock.subtitle)\(stock.isApproximate ? ", approximate profile" : "")")
        .accessibilityValue(stock.id == current ? "Loaded" : (inBag ? "In your bag" : ""))
        .accessibilityHint(inBag ? "Switch to this roll" : "Load in place of the current roll")
    }
}
