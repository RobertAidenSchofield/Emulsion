import ImageIO
import SwiftUI

/// Roll Contact Sheet: the current roll as a 2-column 35mm contact sheet with manual + AI
/// best-frame starring, a Develop shortcut, and earlier rolls below. On iPhone Duo open like a
/// book, it becomes a light table: the roll on the left page, Develop under the loupe on the right.
struct RollView: View {
    let model: CameraModel
    /// Shown as a tab (no Done button) rather than a sheet.
    var embedded = false

    @State private var shots: [Shot] = []
    @State private var selectedRoll: String?          // nil = the most recent roll
    @State private var showBest = false
    @State private var scores: [String: FrameScores.Score] = [:]
    @State private var path: [Shot] = []
    @State private var loupe: Shot?
    @State private var rollTitle: String?
    @Environment(\.dismiss) private var dismiss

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
            Group {
                if let d = bookFold {
                    // Light table: roll | crease | loupe.
                    HStack(spacing: 0) {
                        NavigationStack { sheet(onOpen: { loupe = $0 }) }.frame(width: d.minX)
                        Em.line.frame(width: max(d.width, 1))
                        NavigationStack {
                            if let loupe { DevelopView(shot: loupe, model: model).id(loupe.id) }
                            else {
                                ContentUnavailableView(
                                    "Pick a frame",
                                    systemImage: "rectangle.on.rectangle",
                                    description: Text("It opens here, under the loupe.")
                                )
                            }
                        }
                        .environment(\.colorScheme, .dark)
                    }
                } else {
                    NavigationStack(path: $path) {
                        sheet(onOpen: { path.append($0) })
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
            shots = RollStore.shots()
            if UserDefaults.standard.bool(forKey: "EmulsionOpenNewest"), path.isEmpty, let first = frames.last?.shot {
                path.append(first)
            }
        }
        .task(id: "\(roll?.id ?? "")|\(model.rollVersion)") {
            let current = frames.map(\.shot)
            scores = await FrameScores.shared.cached(current.map(\.id))
            scores = await FrameScores.shared.score(current)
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
                // Header + Develop chip
                HStack(alignment: .top, spacing: Em.space2) {
                    VStack(alignment: .leading, spacing: Em.space1) {
                        Text("Roll")
                            .font(Em.display)
                            .padding(.top, embedded ? Em.space2 : 0)
                        if let rollTitle {
                            Text(rollTitle)
                                .font(Em.body)
                                .foregroundStyle(Em.ink)
                        }
                        if let roll {
                            Text(caption(roll))
                                .emEdge(Em.amber)
                        }
                    }
                    Spacer(minLength: Em.space2)
                    if let target = frames.last?.shot {
                        EmUtilityChip(title: "Develop", mono: false) {
                            onOpen(target)
                        }
                        .padding(.top, embedded ? Em.space2 : 0)
                    }
                }

                if shots.isEmpty {
                    ContentUnavailableView(
                        "No frames yet",
                        systemImage: "film",
                        description: Text("Photos you take appear here as a contact sheet.")
                    )
                    .padding(.vertical, Em.space8)
                } else {
                    EmSegmentedPill(
                        leftTitle: "Contact sheet",
                        rightTitle: "Best frames",
                        isRightSelected: $showBest
                    )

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
        .background(Em.bg)
        .foregroundStyle(Em.ink)
        .toolbar {
            if !embedded { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(embedded ? .hidden : .automatic, for: .navigationBar)
    }

    private func caption(_ roll: FilmRoll) -> String {
        if roll.id == "loose" { return "Loose frames · \(roll.frames.count)" }
        let name = model.catalogue?.stock(roll.stock)?.shortName ?? roll.stock
        let when = Calendar.current.isDateInToday(roll.loadedAt) ? "Loaded today"
            : "Loaded " + roll.loadedAt.formatted(.dateTime.month(.abbreviated).day())
        return "\(name) · \(roll.frames.count) of \(roll.capacity) · " + (roll.isFinished ? "Finished" : when)
    }

    /// 2-column 35mm contact sheet frame cards with inline star toggle.
    private func contactSheet(onOpen: @escaping (Shot) -> Void) -> some View {
        let shown = showBest ? frames.filter { best.contains($0.shot.id) } : frames
        return Group {
            if showBest && shown.isEmpty {
                Text(scores.isEmpty ? "Scoring frames…" : "Tap the star on any frame to mark it as a best frame.")
                    .font(Em.callout)
                    .foregroundStyle(Em.inkMuted)
                    .frame(maxWidth: .infinity)
                    .padding(Em.space6)
                    .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
                    .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
            } else {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: Em.space3), GridItem(.flexible(), spacing: Em.space3)],
                    spacing: Em.space3
                ) {
                    ForEach(shown, id: \.shot.id) { number, shot in
                        let isBest = best.contains(shot.id)
                        frameCard(number: number, shot: shot, isBest: isBest, onOpen: onOpen)
                    }
                }
            }
        }
    }

    private func frameCard(number: Int, shot: Shot, isBest: Bool, onOpen: @escaping (Shot) -> Void) -> some View {
        VStack(alignment: .leading, spacing: Em.space1) {
            ZStack(alignment: .topTrailing) {
                Button { onOpen(shot) } label: {
                    ShotThumbnail(shot: shot, version: model.rollVersion, aspectRatio: 4 / 3)
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        model.toggleStar(shot.id)
                    }
                } label: {
                    Image(systemName: isBest ? "star.fill" : "star")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isBest ? Em.amber : Em.inkMuted)
                        .frame(width: 28, height: 28)
                        .background(Em.surfaceLowest.opacity(0.82), in: .circle)
                }
                .buttonStyle(.plain)
                .padding(Em.space1)
                .accessibilityLabel(isBest ? "Unstar frame \(number)" : "Star frame \(number)")
            }

            Button { onOpen(shot) } label: {
                HStack(spacing: Em.space1) {
                    Text(String(format: "%02d", number) + (isBest ? " ★" : ""))
                        .emEdge(isBest ? Em.amber : Em.inkMuted)
                    Spacer(minLength: Em.space1)
                    Text(scores[shot.id]?.title ?? (model.catalogue?.stock(roll?.stock ?? "")?.shortName ?? "Frame"))
                        .font(Em.labelSm)
                        .foregroundStyle(Em.ink)
                        .lineLimit(1)
                }
                .padding(.horizontal, Em.space1)
                .padding(.top, 2)
                .padding(.bottom, 2)
            }
            .buttonStyle(.plain)
        }
        .padding(Em.space1)
        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: Em.radiusMd)
                .strokeBorder(isBest ? Em.amber : Em.line, lineWidth: isBest ? 1.5 : 1)
        )
        .contextMenu {
            Button(isBest ? "Unstar frame" : "Star as best frame", systemImage: isBest ? "star.slash" : "star") {
                model.toggleStar(shot.id)
            }
            Button("Delete", systemImage: "trash", role: .destructive) {
                try? RollStore.delete(shot)
                shots = RollStore.shots()
            }
        }
    }

    @ViewBuilder private var earlierRolls: some View {
        let others = rolls.filter { $0.id != roll?.id }
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: Em.space2) {
                Text(roll?.id == rolls.first?.id ? "Earlier rolls" : "Other rolls")
                    .font(Em.headline)
                    .padding(.top, Em.space2)

                ForEach(others, id: \.id) { r in
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            selectedRoll = r.id
                            showBest = false
                        }
                    } label: {
                        HStack(spacing: Em.space3) {
                            RollCover(roll: r, shots: shots)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.id == "loose" ? "Loose frames" : (model.catalogue?.stock(r.stock)?.name ?? r.stock))
                                    .font(Em.label)
                                    .foregroundStyle(Em.ink)
                                Text("\(r.frames.count) frame\(r.frames.count == 1 ? "" : "s") · \(r.id == "loose" ? "before rolls" : (r.isFinished ? "finished" : "in progress"))")
                                    .emEdge(Em.inkMuted)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Em.inkMuted)
                        }
                        .padding(Em.space2)
                        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
                        .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
                        .contentShape(.rect)
                    }
                    .buttonStyle(TactileScaleStyle())
                }

                if selectedRoll != nil && selectedRoll != rolls.first?.id {
                    Button("Back to latest roll") { selectedRoll = nil }
                        .buttonStyle(EmButtonStyle(kind: .plain))
                }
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
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } else { Em.surfaceLowest }
        }
        .frame(width: 48, height: 48)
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
    var aspectRatio: CGFloat = 3 / 2
    @State private var image: CGImage?

    var body: some View {
        Em.surfaceLowest
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            }
            .overlay { if !shot.isDeveloped { ProgressView().tint(Em.ink) } }
            .clipShape(.rect(cornerRadius: Em.radiusSm))
            .task(id: "\(shot.id)|\(version)") {
                image = await Thumbnails.load(shot.isDeveloped ? shot.jpeg : shot.dng, maxPixels: 360)
            }
    }
}

extension Color {
    /// A fixed colour (no theme).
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
