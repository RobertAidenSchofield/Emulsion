import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Library & Albums: date-grouped 3-column grid with stock filters, multi-select mode,
/// auto-organized Albums (Favorites, Imported, and per-stock albums), and Photos/Files import.
/// On iPhone Duo open like a book it becomes a light table: Library on the left, Develop on the right.
struct LibraryView: View {
    let model: CameraModel

    @State private var items: [LibraryItem] = []
    @State private var path: [Shot] = []
    @State private var loupe: Shot?
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingFiles = false
    @State private var showingPhotos = false
    @State private var importing = 0
    @State private var failure: String?

    @State private var showAlbums = false
    @State private var selectedStockFilter: String? = nil  // nil = All, "_favorites" = Favorites
    @State private var showingSearch = false
    @State private var searchQuery = ""
    @State private var selectMode = false
    @State private var selectedIDs: Set<String> = []

    struct LibraryItem: Identifiable, Hashable {
        let shot: Shot
        let stockID: String
        let stockName: String
        let stockCode: String
        let capturedAt: Date

        var id: String { shot.id }
    }

    struct AlbumSummary: Identifiable {
        let id: String
        let title: String
        let count: Int
        let cover: Shot
        let filterKey: String?
        let accentCount: Bool
    }

    private var availableStocks: [(id: String, name: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for item in items where !item.stockID.isEmpty && seen.insert(item.stockID).inserted {
            result.append((item.stockID, item.stockName))
        }
        return result
    }

    private var filteredItems: [LibraryItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespaces).lowercased()
        return items.filter { item in
            if let f = selectedStockFilter {
                if f == "_favorites" {
                    if !model.starredIDs.contains(item.id) { return false }
                } else if f == "_imported" {
                    if !item.shot.isImported { return false }
                } else if item.stockID != f {
                    return false
                }
            }
            if !q.isEmpty {
                return item.stockName.lowercased().contains(q) || item.stockCode.lowercased().contains(q)
            }
            return true
        }
    }

    private var dateGroups: [(title: String, items: [LibraryItem])] {
        let cal = Calendar.current
        let grouped = Dictionary(grouping: filteredItems) { cal.startOfDay(for: $0.capturedAt) }
        return grouped.keys.sorted(by: >).map { day in
            let label = day.formatted(.dateTime.month(.abbreviated).day())
            let dayItems = (grouped[day] ?? []).sorted { $0.capturedAt > $1.capturedAt }
            return (label, dayItems)
        }
    }

    private var albums: [AlbumSummary] {
        var list: [AlbumSummary] = []
        let favs = items.filter { model.starredIDs.contains($0.id) }
        if let cover = favs.first?.shot {
            list.append(AlbumSummary(id: "_favorites", title: "Favorites", count: favs.count,
                                     cover: cover, filterKey: "_favorites", accentCount: true))
        }
        let imported = items.filter { $0.shot.isImported }
        if let cover = imported.first?.shot {
            list.append(AlbumSummary(id: "_imported", title: "Imported", count: imported.count,
                                     cover: cover, filterKey: "_imported", accentCount: false))
        }
        for (stockID, stockName) in availableStocks {
            let group = items.filter { $0.stockID == stockID }
            if let cover = group.first?.shot {
                list.append(AlbumSummary(id: stockID, title: stockName, count: group.count,
                                         cover: cover, filterKey: stockID, accentCount: false))
            }
        }
        return list
    }

    var body: some View {
        GeometryReader { geo in
            let bookFold = geo.reservedRegions(kind: .division)
                .first(where: { $0.isActive && $0.frame.height > $0.frame.width && $0.frame.width > 0 })?.frame
            Group {
                if let d = bookFold {
                    HStack(spacing: 0) {
                        NavigationStack { grid(onOpen: { loupe = $0 }) }.frame(width: d.minX)
                        Em.line.frame(width: max(d.width, 1))
                        NavigationStack {
                            if let loupe { DevelopView(shot: loupe, model: model).id(loupe.id) }
                            else {
                                ContentUnavailableView(
                                    "Pick a photo",
                                    systemImage: "photo",
                                    description: Text("It opens here to edit.")
                                )
                            }
                        }
                        .environment(\.colorScheme, .dark)
                    }
                } else {
                    NavigationStack(path: $path) {
                        grid(onOpen: { path.append($0) })
                            .navigationDestination(for: Shot.self) { DevelopView(shot: $0, model: model) }
                    }
                }
            }
            .onChange(of: bookFold != nil) { _, isBook in
                if isBook, let active = path.last {
                    loupe = active
                    path.removeAll()
                } else if !isBook, let active = loupe, path.isEmpty {
                    path = [active]
                }
            }
        }
        .task(id: model.rollVersion) {
            reloadItems()
            if UserDefaults.standard.bool(forKey: "EmulsionOpenNewest"), path.isEmpty, let first = items.first?.shot {
                path.append(first)
            }
        }
        .onChange(of: picked) { _, newItems in
            guard !newItems.isEmpty else { return }
            picked = []
            Task { await importItems(newItems) }
        }
        .photosPicker(isPresented: $showingPhotos, selection: $picked, matching: .images, preferredItemEncoding: .current)
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    // MARK: Main Grid & Albums

    private func grid(onOpen: @escaping (Shot) -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Em.space4) {
                header

                if showingSearch {
                    searchBar
                }

                EmSegmentedPill(
                    leftTitle: "All Photos",
                    rightTitle: "Albums",
                    isRightSelected: $showAlbums
                )

                if importing > 0 {
                    HStack(spacing: Em.space2) {
                        ProgressView().tint(Em.amber)
                        Text("Importing \(importing)…").font(Em.callout).foregroundStyle(Em.inkMuted)
                    }
                }
                if let failure {
                    Text(failure).font(Em.callout).foregroundStyle(Em.danger)
                }

                if selectMode && !selectedIDs.isEmpty {
                    selectionBar
                }

                if items.isEmpty && importing == 0 {
                    emptyState
                } else if showAlbums {
                    albumsGrid
                } else {
                    allPhotosPanel(onOpen: onOpen)
                }
            }
            .padding(.horizontal, Em.space4)
            .padding(.bottom, Em.space8)
        }
        .background(Em.bg)
        .foregroundStyle(Em.ink)
        .toolbar(.hidden, for: .navigationBar)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: Em.space2) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Library").font(Em.display)
                Text("\(items.count) FRAMES · \(albums.count) ALBUMS").emEdge(Em.inkMuted)
            }
            Spacer(minLength: Em.space2)
            HStack(spacing: Em.space2) {
                EmCircleButton(symbol: "magnifyingglass", label: "Search library", active: showingSearch) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showingSearch.toggle()
                        if !showingSearch { searchQuery = "" }
                    }
                }
                importMenu
                EmUtilityChip(
                    title: selectMode ? "Done" : "Select",
                    mono: false,
                    filled: selectMode
                ) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selectMode.toggle()
                        if !selectMode { selectedIDs.removeAll() }
                    }
                }
            }
        }
        .padding(.top, Em.space2)
    }

    private var searchBar: some View {
        HStack(spacing: Em.space2) {
            Image(systemName: "magnifyingglass").foregroundStyle(Em.inkMuted)
            TextField("Filter by film stock", text: $searchQuery)
                .font(Em.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Em.inkMuted)
                }
            }
        }
        .padding(.horizontal, Em.space4)
        .frame(minHeight: Em.tapMin)
        .background(Em.surfaceLow, in: .capsule)
        .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
    }

    private var selectionBar: some View {
        HStack {
            Text("\(selectedIDs.count) selected").emEdge(Em.amber)
            Spacer()
            Button("Delete", role: .destructive) {
                deleteSelected()
            }
            .font(Em.labelSm.weight(.semibold))
            .foregroundStyle(Em.danger)
            .padding(.horizontal, Em.space3)
            .padding(.vertical, 6)
            .background(Em.surface, in: .capsule)
            .overlay(Capsule().strokeBorder(Em.danger.opacity(0.6), lineWidth: 1))
        }
        .padding(Em.space3)
        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
    }

    private func allPhotosPanel(onOpen: @escaping (Shot) -> Void) -> some View {
        VStack(alignment: .leading, spacing: Em.space4) {
            // Film stock filter chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Em.space1) {
                    stockFilterChip("All", key: nil)
                    if !model.starredIDs.isEmpty {
                        stockFilterChip("Favorites", key: "_favorites")
                    }
                    ForEach(availableStocks, id: \.id) { s in
                        stockFilterChip(s.name, key: s.id)
                    }
                }
            }
            .scrollClipDisabled()

            // Date-grouped 3-column square grid
            ForEach(dateGroups, id: \.title) { group in
                VStack(alignment: .leading, spacing: Em.space2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(group.title).font(Em.headline)
                        Spacer()
                        Text("\(group.items.count) FRAME\(group.items.count == 1 ? "" : "S")")
                            .emEdge(Em.inkMuted)
                    }

                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: Em.space1), count: 3),
                        spacing: Em.space1
                    ) {
                        ForEach(group.items) { item in
                            photoTile(item, onOpen: onOpen)
                        }
                    }
                }
            }
        }
    }

    private func photoTile(_ item: LibraryItem, onOpen: @escaping (Shot) -> Void) -> some View {
        let isStarred = model.starredIDs.contains(item.id)
        let isSelected = selectedIDs.contains(item.id)

        return Button {
            if selectMode {
                if isSelected { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
            } else {
                onOpen(item.shot)
            }
        } label: {
            ZStack {
                ShotThumbnail(shot: item.shot, version: model.rollVersion, aspectRatio: 1)

                VStack {
                    HStack {
                        Spacer()
                        if selectMode {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(isSelected ? Em.amber : Em.shutterWhite.opacity(0.85))
                                .padding(4)
                        } else if isStarred {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Em.amber)
                                .padding(4)
                        }
                    }
                    Spacer()
                    HStack {
                        Text(item.stockCode)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(isStarred ? Em.amber : Em.ink)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(Em.surfaceLowest.opacity(0.85), in: .rect(cornerRadius: 4))
                        Spacer()
                    }
                    .padding(4)
                }
            }
            .clipShape(.rect(cornerRadius: Em.radiusSm))
            .overlay(
                RoundedRectangle(cornerRadius: Em.radiusSm)
                    .strokeBorder(isSelected ? Em.amber : Em.line, lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(isStarred ? "Unstar" : "Favorite", systemImage: isStarred ? "star.slash" : "star") {
                model.toggleStar(item.id)
            }
            Button("Delete", systemImage: "trash", role: .destructive) {
                deleteShot(item.shot)
            }
        }
    }

    private var albumsGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: Em.space3), GridItem(.flexible(), spacing: Em.space3)],
            spacing: Em.space3
        ) {
            ForEach(albums) { album in
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        selectedStockFilter = album.filterKey
                        showAlbums = false
                    }
                } label: {
                    VStack(alignment: .leading, spacing: Em.space2) {
                        ShotThumbnail(shot: album.cover, version: model.rollVersion, aspectRatio: 1)
                        HStack {
                            Text(album.title)
                                .font(Em.label)
                                .foregroundStyle(Em.ink)
                                .lineLimit(1)
                            Spacer(minLength: Em.space1)
                            Text("\(album.count)")
                                .emEdge(album.accentCount ? Em.amber : Em.inkMuted)
                        }
                    }
                    .padding(Em.space2)
                    .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
                    .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
                }
                .buttonStyle(TactileScaleStyle())
            }
        }
    }

    private func stockFilterChip(_ title: String, key: String?) -> some View {
        let on = selectedStockFilter == key
        return Button {
            withAnimation(.easeOut(duration: 0.14)) { selectedStockFilter = key }
        } label: {
            Text(title)
                .font(Em.labelSm.weight(.semibold))
                .foregroundStyle(on ? Em.onAmber : Em.ink)
                .padding(.horizontal, Em.space3)
                .frame(minHeight: 32)
                .background(on ? Em.amber : Em.surface, in: .capsule)
                .overlay(Capsule().strokeBorder(on ? Em.amber : Em.line, lineWidth: 1))
        }
        .buttonStyle(TactileScaleStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var emptyState: some View {
        VStack(spacing: Em.space4) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44))
                .foregroundStyle(Em.inkMuted)
            Text("Import photos to develop them through any of Emulsion's 72 film stocks.")
                .font(Em.callout)
                .foregroundStyle(Em.inkMuted)
                .multilineTextAlignment(.center)
            PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
                Text("Import from Photos")
            }
            .buttonStyle(EmButtonStyle(kind: .primary))
            Button("Import from Files") { showingFiles = true }
                .buttonStyle(EmButtonStyle(kind: .plain))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Em.space8)
    }

    private var importMenu: some View {
        Menu {
            Button("Import from Photos", systemImage: "photo.on.rectangle") { showingPhotos = true }
            Button("Import from Files", systemImage: "folder") { showingFiles = true }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Em.ink)
                .frame(width: 36, height: 36)
                .background(Em.surface, in: .circle)
                .overlay(Circle().strokeBorder(Em.line, lineWidth: 1))
                .frame(minWidth: Em.tapMin, minHeight: Em.tapMin)
        }
        .accessibilityLabel("Import photos")
    }

    // MARK: Data & Importing

    private func reloadItems() {
        let imported = LibraryStore.shots()
        let rollShots = RollStore.shots()
        var seen = Set<String>()
        let allShots = (imported + rollShots).filter { seen.insert($0.id).inserted }
        items = allShots.map { shot in
            let recipe = shot.recipe()
            let stockID = recipe?.film ?? ""
            let stock = model.catalogue?.stock(stockID)
            let name = stock?.shortName ?? (stockID.isEmpty ? "Film" : stockID)
            return LibraryItem(
                shot: shot,
                stockID: stockID,
                stockName: name,
                stockCode: shortFilmCode(name),
                capturedAt: recipe?.capturedAt ?? .distantPast
            )
        }
        .sorted { $0.capturedAt > $1.capturedAt }
    }

    private func shortFilmCode(_ name: String) -> String {
        let words = name.split(separator: " ")
        if words.count >= 2, let first = words.first?.prefix(1), let last = words.last, last.first?.isNumber == true {
            return (String(first) + String(last)).uppercased()
        }
        return String(name.prefix(5)).uppercased()
    }

    private func deleteShot(_ shot: Shot) {
        if shot.isImported { try? LibraryStore.delete(shot) } else { try? RollStore.delete(shot) }
        reloadItems()
    }

    private func deleteSelected() {
        for item in items where selectedIDs.contains(item.id) {
            if item.shot.isImported { try? LibraryStore.delete(item.shot) } else { try? RollStore.delete(item.shot) }
        }
        selectedIDs.removeAll()
        selectMode = false
        reloadItems()
    }

    private func importItems(_ items: [PhotosPickerItem]) async {
        failure = nil
        importing += items.count
        var failed = 0
        for item in items {
            defer { importing -= 1 }
            do {
                guard let photo = try await item.loadTransferable(type: ImportedPhoto.self) else { failed += 1; continue }
                model.registerImport(photo.url)
            } catch {
                failed += 1
            }
        }
        if failed > 0 { failure = "\(failed) photo\(failed == 1 ? "" : "s") couldn't be imported." }
        reloadItems()
    }

    private func importFiles(_ urls: [URL]) {
        failure = nil
        var failed = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let copy = try? LibraryStore.adopt(url) { model.registerImport(copy) } else { failed += 1 }
        }
        if failed > 0 { failure = "\(failed) file\(failed == 1 ? "" : "s") couldn't be imported." }
        reloadItems()
    }
}

/// A photo from the picker, copied into the Library. RAW first, so a RAW + JPEG photo
/// comes in as its RAW.
struct ImportedPhoto: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .rawImage) { ImportedPhoto(url: try LibraryStore.adopt($0.file)) }
        FileRepresentation(importedContentType: .image) { ImportedPhoto(url: try LibraryStore.adopt($0.file)) }
    }
}
