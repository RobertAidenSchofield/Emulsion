import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The Library: photos imported from Photos or Files, each developed through a film and edited
/// in Develop like a shot. On iPhone Duo's inner display open like a book it is a light table:
/// the photos on the left page, the one being edited on the right.
struct LibraryView: View {
    let model: CameraModel
    var openCamera: (() -> Void)? = nil
    var onSwitchCollection: (() -> Void)? = nil

    @State private var shots: [Shot] = []
    @State private var path: [Shot] = []
    @State private var loupe: Shot?
    @State private var session = EditSession()
    @State private var selectedID: String?
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingFiles = false
    /// The Photos picker, presented from the screen: a PhotosPicker inside the Import menu goes
    /// away with the menu before it can present, so the menu only sets this.
    @State private var showingPhotos = false
    @State private var importing = 0
    @State private var failure: String?
    @State private var showFavoritesOnly = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

    private var favoriteCount: Int {
        shots.filter { model.starredIDs.contains($0.id) }.count
    }

    private var displayedShots: [Shot] {
        showFavoritesOnly ? shots.filter { model.starredIDs.contains($0.id) } : shots
    }

    var body: some View {
        GeometryReader { geo in
            let bookFold = geo.reservedRegions(kind: .division)
                .first(where: { $0.isActive && $0.frame.height > $0.frame.width && $0.frame.width > 0 })?.frame
            let isTwoPane = bookFold != nil || horizontalSizeClass == .regular
            let leftWidth = bookFold?.minX ?? min(max(geo.size.width * 0.42, 300), 420)
            Group {
                if isTwoPane {
                    HStack(spacing: 0) {
                        NavigationStack { grid(onOpen: { shot in
                            guard shot != loupe else { return }
                            session.leave { loupe = shot; selectedID = shot.id }
                        }) }.frame(width: leftWidth)
                        if let d = bookFold {
                            Em.line.opacity(0.45).frame(width: max(d.width, 1))
                        } else {
                            Em.line.opacity(0.45).frame(width: 1)
                        }
                        NavigationStack {
                            if let loupe { DevelopView(shot: loupe, model: model, session: session, closePane: { self.loupe = nil }).id(loupe.id) }
                            else { ContentUnavailableView("Pick a photo", systemImage: "photo",
                                                         description: Text("It opens here to edit.")) }
                        }
                        .background(Color.black)
                        .environment(\.colorScheme, .dark)
                    }
                } else {
                    NavigationStack(path: $path) {
                        grid(onOpen: { selectedID = $0.id; path.append($0) })
                            .navigationDestination(for: Shot.self) { DevelopView(shot: $0, model: model, session: session) }
                    }
                }
            }
            .onChange(of: isTwoPane) { _, split in
                if split, let active = path.last {
                    loupe = active
                    path.removeAll()
                } else if !split, let active = loupe, path.isEmpty {
                    path = [active]
                    loupe = nil
                }
            }
        }
        .onChange(of: path) { _, new in
            if new.isEmpty && loupe == nil { session.close {} }
        }
        .task(id: model.rollVersion) {
            shots = LibraryStore.shots()
            // `-EmulsionOpenNewest YES` (launch argument) opens the newest photo in Develop.
            if UserDefaults.standard.bool(forKey: "EmulsionOpenNewest"), path.isEmpty, let first = shots.first {
                path.append(first)
            }
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await importItems(items) }
        }
        .photosPicker(isPresented: $showingPhotos, selection: $picked, matching: .images, preferredItemEncoding: .current)
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { failure = "Check access to the file and try again." }
            }
        }
    }

    private func grid(onOpen: @escaping (Shot) -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Em.space4) {
                HStack(alignment: .firstTextBaseline) {
                    if !shots.isEmpty {
                        Text(showFavoritesOnly ? "\(displayedShots.count) favorites" : "\(shots.count) imported")
                            .font(.subheadline).foregroundStyle(Em.inkMuted)
                    }
                    if favoriteCount > 0 {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { showFavoritesOnly.toggle() }
                        } label: {
                            Label("Favorites", systemImage: showFavoritesOnly ? "star.fill" : "star")
                                .font(Em.label)
                                .foregroundStyle(showFavoritesOnly ? Em.onAmber : Em.amber)
                                .padding(.horizontal, Em.space3)
                                .frame(minHeight: 32)
                                .background(showFavoritesOnly ? Em.amber : Em.surfaceRaised, in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(showFavoritesOnly ? .isSelected : [])
                    }
                    Spacer()
                    if !shots.isEmpty && toolbarVerticalEdge == nil { importMenu }
                }
                .padding(.top, Em.space2)
                if shots.isEmpty {
                    Text("Import from Photos or Files to apply a film. Camera shots are in Roll.")
                        .font(Em.callout).foregroundStyle(Em.inkMuted)
                }
                if importing > 0 {
                    HStack(spacing: Em.space2) {
                        ProgressView().tint(Em.ink)
                        Text("Importing \(importing)…").font(Em.callout).foregroundStyle(Em.inkMuted)
                    }
                }
                if let failure { Text(failure).font(Em.callout).foregroundStyle(Em.danger) }

                if shots.isEmpty && importing == 0 {
                    VStack(spacing: Em.space4) {
                        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 44)).foregroundStyle(Em.inkMuted)
                        PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
                            Text("Import from Photos")
                        }
                        .buttonStyle(EmButtonStyle(kind: .primary))
                        Button("Import from Files") { showingFiles = true }
                            .buttonStyle(EmButtonStyle(kind: .plain))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Em.space8)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 3)], spacing: 3) {
                        ForEach(displayedShots) { shot in
                            let isStarred = model.starredIDs.contains(shot.id)
                            Button { onOpen(shot) } label: {
                                ShotThumbnail(shot: shot, version: model.rollVersion, pending: model.pendingFrames.contains(shot.id))
                                    .overlay(RoundedRectangle(cornerRadius: Em.radiusSm).strokeBorder(selectedID == shot.id ? Em.amber : .clear, lineWidth: 2))
                                    .overlay(alignment: .topTrailing) {
                                        if isStarred {
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(Em.amber)
                                                .padding(5)
                                                .background(.black.opacity(0.6), in: .circle)
                                                .padding(4)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(isStarred ? "Unstar" : "Favorite", systemImage: isStarred ? "star.slash" : "star") {
                                    model.toggleStar(shot.id)
                                    if showFavoritesOnly && favoriteCount == 0 { showFavoritesOnly = false }
                                }
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    guard session.draft?.shot != shot else { return }
                                    try? LibraryStore.delete(shot)
                                    shots = LibraryStore.shots()
                                }
                                .disabled(session.draft?.shot == shot)
                            }
                            .accessibilityLabel("Photo\(isStarred ? ", favorite" : "")\(shot.isDeveloped ? "" : (model.pendingFrames.contains(shot.id) ? ", developing" : ", needs development"))")
                            .accessibilityHint("Edit")
                        }
                    }
                }
            }
            .padding(.horizontal, Em.space4)
            .padding(.bottom, Em.space8)
        }
        .background(Color.black)
        .foregroundStyle(Em.ink)
        .toolbar {
            if toolbarVerticalEdge != nil {
                if let openCamera {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: openCamera) { Label("Camera", systemImage: "chevron.down") }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button("From Photos", systemImage: "photo.on.rectangle") { showingPhotos = true }
                        Button("From Files", systemImage: "folder") { showingFiles = true }
                    } label: {
                        Label("Import", systemImage: "plus")
                    }
                    .tint(Em.amber)
                    if let onSwitchCollection {
                        Button(action: onSwitchCollection) { Label("Roll", systemImage: "film") }
                    }
                }
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(toolbarVerticalEdge == nil ? .hidden : .automatic, for: .navigationBar)
    }

    private var importMenu: some View {
        Menu {
            Button("From Photos", systemImage: "photo.on.rectangle") { showingPhotos = true }
            Button("From Files", systemImage: "folder") { showingFiles = true }
        } label: {
            Label("Import", systemImage: "plus")
                .font(Em.headline)
                .foregroundStyle(Em.amber)
                .frame(minHeight: Em.tapMin)
        }
        .accessibilityLabel("Import photos")
    }

    // MARK: Importing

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
        shots = LibraryStore.shots()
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
        shots = LibraryStore.shots()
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
