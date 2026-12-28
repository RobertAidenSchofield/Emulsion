import ImageIO
import SwiftUI

/// The Roll (Emulsion design, page 3): the current roll as a contact sheet, its best frames,
/// and earlier rolls. Tap a frame to develop it; long-press to delete. On iPhone Duo's inner
/// display open like a book, it becomes a light table: the roll on the left page, the frame
/// under the loupe (Develop) on the right.
struct RollView: View {
    let model: CameraModel
    /// Shown as a tab (no Done button) rather than a sheet.
    var embedded = false
    var openCamera: (() -> Void)? = nil
    var onSwitchCollection: (() -> Void)? = nil

    @State private var shots: [Shot] = []
    @State private var selectedRoll: String?          // nil = the most recent roll
    @State private var showBest = false
    @State private var scores: [String: FrameScores.Score] = [:]
    @State private var path: [Shot] = []
    @State private var loupe: Shot?
    @State private var session = EditSession()
    @State private var selectedID: String?
    @State private var rollTitle: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

    /// Rolls with at least one frame on disk, newest first, plus loose frames from before rolls.
    private var rolls: [FilmRoll] {
        let onDisk = Set(shots.map(\.id))
        var list = model.rolls.filter { $0.frames.contains(where: onDisk.contains) }
            .sorted { ($0.frames.last ?? "") > ($1.frames.last ?? "") }
        let inRolls = Set(model.rolls.flatMap(\.frames))
        let loose = shots.filter { !inRolls.contains($0.id) }.map(\.id).sorted()
        if !loose.isEmpty {
            list.append(FilmRoll(id: "loose", stock: "", capacity: loose.count, frames: loose,
                                 loadedAt: .distantPast, finishedAt: .distantPast))
        }
        return list
    }

    private var roll: FilmRoll? { rolls.first { $0.id == selectedRoll } ?? rolls.first }

    /// The roll's frames on disk, in shooting order, with their frame numbers.
    private var frames: [(number: Int, shot: Shot)] {
        guard let roll else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: shots.map { ($0.id, $0) })
        return roll.frames.enumerated().compactMap { i, id in byID[id].map { (i + 1, $0) } }
    }

    private var bestFrames: FrameScores.Best { FrameScores.best(scores) }
    private var best: Set<String> { bestFrames.ids.union(model.starredIDs) }

    var body: some View {
        GeometryReader { geo in
            let bookFold = geo.reservedRegions(kind: .division)
                .first(where: { $0.isActive && $0.frame.height > $0.frame.width && $0.frame.width > 0 })?.frame
            let isTwoPane = bookFold != nil || horizontalSizeClass == .regular
            let leftWidth = bookFold?.minX ?? min(max(geo.size.width * 0.42, 300), 420)
            Group {
                if isTwoPane {
                    // Light table on regular width (open flat) and book-fold: roll | crease | loupe.
                    HStack(spacing: 0) {
                        NavigationStack { sheet(onOpen: { shot in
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
                            else { ContentUnavailableView("Pick a frame", systemImage: "rectangle.on.rectangle",
                                                         description: Text("It opens here, under the loupe.")) }
                        }
                        .background(Color.black)
                        .environment(\.colorScheme, .dark)
                    }
                } else {
                    NavigationStack(path: $path) {
                        sheet(onOpen: { selectedID = $0.id; path.append($0) })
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
            shots = RollStore.shots()
            // `-EmulsionOpenNewest YES` (launch argument) opens the newest frame in Develop.
            if UserDefaults.standard.bool(forKey: "EmulsionOpenNewest"), path.isEmpty, let first = frames.last?.shot {
                path.append(first)
            }
        }
        .task(id: "\(roll?.id ?? "")|\(model.rollVersion)") {
            let current = frames.map(\.shot)
            scores = await FrameScores.shared.cached(current.map(\.id))
            scores = await FrameScores.shared.score(current)
            // Titles and the roll's name come from Apple Intelligence, after the stars.
            scores = await FrameScores.shared.title(current)
            if let roll, roll.id != "loose" {
                rollTitle = await FrameScores.shared.rollTitle(roll, filmName: model.catalogue?.stock(roll.stock)?.name ?? roll.stock)
            } else {
                rollTitle = nil
            }
        }
    }

    private func sheet(onOpen: @escaping (Shot) -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Em.space4) {
                VStack(alignment: .leading, spacing: Em.space1) {
                    if !embedded { Text("Roll").font(Em.title) }
                    if let rollTitle { Text(rollTitle).font(Em.title).foregroundStyle(Em.ink) }
                    if let roll { Text(caption(roll)).emEdge() }
                }
                if shots.isEmpty {
                    ContentUnavailableView("No frames yet", systemImage: "film",
                                           description: Text("Photos you take appear here as a contact sheet."))
                    if let openCamera {
                        Button("Open Camera", action: openCamera).buttonStyle(EmButtonStyle(kind: .primary))
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    segmented
                    contactSheet(onOpen: onOpen)
                    if showBest, let note = bestFrames.note {
                        Text(note).font(Em.callout).foregroundStyle(Em.inkMuted)
                    }
                    earlierRolls
                }
            }
            .padding(.horizontal, Em.space4)
            .padding(.bottom, Em.space8)
        }
        .background(Color.black)
        .foregroundStyle(Em.ink)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            } else if toolbarVerticalEdge != nil {
                if let openCamera {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: openCamera) { Label("Camera", systemImage: "chevron.down") }
                    }
                }
                if let onSwitchCollection {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onSwitchCollection) { Label("Library", systemImage: "photo.on.rectangle") }
                            .tint(Em.amber)
                    }
                }
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        // On iPhone Duo, show the native bar so controls sit in the 84 pt vertical bar instead of taking top height.
        .toolbar(embedded && toolbarVerticalEdge == nil ? .hidden : .automatic, for: .navigationBar)
    }

    private func caption(_ roll: FilmRoll) -> String {
        if roll.id == "loose" { return "Loose frames · \(roll.frames.count)" }
        let name = model.catalogue?.stock(roll.stock)?.shortName ?? roll.stock
        let when = Calendar.current.isDateInToday(roll.loadedAt) ? "loaded today"
            : "loaded " + roll.loadedAt.formatted(.dateTime.day().month(.abbreviated))
        return "\(name) · \(roll.frames.count) of \(roll.capacity) · " + (roll.isFinished ? "finished" : when)
    }

    private var segmented: some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { b in
                let on = showBest == b
                Button { withAnimation(.easeOut(duration: 0.2)) { showBest = b } } label: {
                    Text(b ? "Best frames" : "Contact sheet").font(Em.label)
                        .foregroundStyle(on ? Em.ink : Em.inkMuted)
                        .frame(maxWidth: .infinity, minHeight: Em.tapMin)
                        .foregroundStyle(on ? Em.amber : Em.inkMuted)
                        .overlay(alignment: .bottom) { if on { Rectangle().fill(Em.amber).frame(height: 2) } }
                }
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }

    }

    /// Dark card of frames whatever the theme: a contact sheet is a print of negatives.
    /// Uses an even column count (2) so frames divide cleanly on either side of a fold.
    private func contactSheet(onOpen: @escaping (Shot) -> Void) -> some View {
        let shown = showBest ? frames.filter { best.contains($0.shot.id) } : frames
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Em.space3), count: 2), spacing: Em.space3) {
            ForEach(shown, id: \.shot.id) { number, shot in
                let isBest = best.contains(shot.id)
                let isStarred = model.starredIDs.contains(shot.id)
                VStack(alignment: .leading, spacing: Em.space1) {
                    Button { onOpen(shot) } label: {
                        ShotThumbnail(shot: shot, version: model.rollVersion, pending: model.pendingFrames.contains(shot.id))
                            .overlay(RoundedRectangle(cornerRadius: Em.radiusSm).strokeBorder(selectedID == shot.id ? Em.amber : .clear, lineWidth: 2))
                            .padding(isBest ? 3 : 0)
                            .overlay(RoundedRectangle(cornerRadius: Em.radiusSm + 3).strokeBorder(isBest ? Em.amber : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .topTrailing) {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { model.toggleStar(shot.id) }
                        } label: {
                            Image(systemName: isStarred ? "star.fill" : "star")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isStarred ? Em.amber : .white.opacity(0.85))
                                .padding(6)
                                .background(.black.opacity(0.6), in: .circle)
                        }
                        .buttonStyle(.plain)
                        .padding(isBest ? 6 : 4)
                        .accessibilityLabel(isStarred ? "Unstar frame \(number)" : "Star frame \(number)")
                    }
                    Text(String(format: "%02d", number) + (isBest ? " ★" : ""))
                        .font(Em.edge)
                        .foregroundStyle(isBest ? Color(hex: 0xffa630) : Color(hex: 0xa3a0a8))
                    if let title = scores[shot.id]?.title {
                        Text(title).font(.caption2).foregroundStyle(Color(hex: 0xd6d3d9)).lineLimit(1)
                    }
                }
                .contextMenu {
                    Button(isStarred ? "Unstar frame" : "Star as best frame", systemImage: isStarred ? "star.slash" : "star") {
                        model.toggleStar(shot.id)
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        guard session.draft?.shot != shot else { return }
                        try? RollStore.delete(shot)
                        shots = RollStore.shots()
                    }
                    .disabled(session.draft?.shot == shot)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Frame \(number)\(scores[shot.id]?.title.map { ", " + $0 } ?? "")\(isBest ? ", best frame" : "")\(shot.isDeveloped ? "" : (model.pendingFrames.contains(shot.id) ? ", developing" : ", needs development"))")
            }
        }

        .overlay {
            if showBest && shown.isEmpty {
                Text(scores.isEmpty ? "Scoring frames…" : "Tap the star on any frame to mark it as a best frame.")
                    .font(Em.callout).foregroundStyle(Color(hex: 0xa3a0a8)).padding(Em.space6)
            }
        }

    }

    @ViewBuilder private var earlierRolls: some View {
        let others = rolls.filter { $0.id != roll?.id }
        if !others.isEmpty {
            Text(roll?.id == rolls.first?.id ? "Earlier rolls" : "Other rolls").font(Em.title).padding(.top, Em.space2)
            VStack(spacing: 0) {
                ForEach(Array(others.enumerated()), id: \.element.id) { i, r in
                    Button { withAnimation(.easeOut(duration: 0.2)) { selectedRoll = r.id; showBest = false } } label: {
                        HStack(spacing: Em.space3) {
                            RollCover(roll: r, shots: shots)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.id == "loose" ? "Loose frames" : (model.catalogue?.stock(r.stock)?.name ?? r.stock))
                                    .font(Em.headline)
                                Text("\(r.frames.count) frames · \(r.id == "loose" ? "before rolls" : (r.isFinished ? "finished" : "in progress"))")
                                    .font(Em.callout).foregroundStyle(Em.inkMuted)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Em.inkMuted)
                        }
                        .padding(Em.space3)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    if i < others.count - 1 { Em.line.frame(height: 1).padding(.leading, Em.space3) }
                }
            }
            .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
            .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
            if selectedRoll != nil && selectedRoll != rolls.first?.id {
                Button("Back to the latest roll") { selectedRoll = nil }.buttonStyle(EmButtonStyle(kind: .plain))
            }
        }
    }
}

/// A roll's first frame as its cover.
private struct RollCover: View {
    let roll: FilmRoll
    let shots: [Shot]
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } else { Em.surfaceRaised }
        }
        .frame(width: 52, height: 52)
        .clipShape(.rect(cornerRadius: Em.radiusSm))
        .task(id: roll.id) {
            if let shot = shots.first(where: { roll.frames.first == $0.id }) {
                image = await Thumbnails.load(shot.isDeveloped ? shot.jpeg : shot.dng, maxPixels: 160)
            }
        }
    }
}

/// One frame: the developed JPEG, or the RAW's own preview while it develops.
struct ShotThumbnail: View {
    let shot: Shot
    let version: Int
    var pending = false
    @State private var image: CGImage?

    var body: some View {
        Color(hex: 0x232327)
            .aspectRatio(3 / 2, contentMode: .fit)
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            }
            .overlay {
                if !shot.isDeveloped {
                    if pending { ProgressView().tint(.white) }
                    else {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.white)
                            .padding(6).background(.black.opacity(0.8), in: .circle)
                    }
                }
            }
            .clipShape(.rect(cornerRadius: Em.radiusSm))
            .task(id: "\(shot.id)|\(version)") {
                image = await Thumbnails.load(shot.isDeveloped ? shot.jpeg : shot.dng, maxPixels: 360)
            }
    }
}

extension Color {
    /// A fixed colour (no theme): the contact sheet stays dark in the light library.
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
}

/// Small images read off the main thread (embedded previews when the file has one).
enum Thumbnails {
    static func load(_ url: URL, maxPixels: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) { () -> SendableImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(SendableImage.init)
        }.value?.image
    }
}

struct SendableImage: @unchecked Sendable { let image: CGImage }
