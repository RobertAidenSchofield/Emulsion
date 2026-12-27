import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Export & Share Sheet: real end-to-end export pipeline for JPEG, true 16-bit Display P3 TIFF
/// (`CIFormat.RGBA16`), and original DNG RAW, with Lanczos resolution scaling, 35mm film border
/// sync, EXIF/IPTC/TIFF recipe metadata injection (or stripping), on-demand ShareLink, and Photos save.
struct ExportSheet: View {
    let edit: DevelopModel
    @Environment(\.dismiss) private var dismiss

    enum ExportFormat: String, CaseIterable {
        case jpeg = "JPEG"
        case tiff = "TIFF 16-bit"
        case raw = "DNG RAW"

        var renderFormat: ExportImageFormat? {
            switch self {
            case .jpeg: .jpeg
            case .tiff: .tiff16
            case .raw: nil
            }
        }
    }

    enum ExportResolution: String, CaseIterable {
        case original = "Original"
        case large = "Large"
        case web = "Web"

        var maxLongEdge: CGFloat? {
            switch self {
            case .original: nil
            case .large: 2048
            case .web: 1080
            }
        }
    }

    @State private var format: ExportFormat = .jpeg
    @State private var resolution: ExportResolution = .original
    @State private var includeMetadata = true
    @State private var isExporting = false
    @State private var statusText: String?
    @State private var lastOutput: DevelopModel.ExportOutput?
    @State private var shareActivityURL: URL?

    private var frameLabel: String {
        let num = edit.recipe.frame.map { String(format: "Frame %02d", $0) } ?? (edit.shot.isImported ? "Library" : "Frame")
        let stock = edit.stock?.shortName ?? "Film"
        return "\(num) · \(stock)"
    }

    private var rawLabel: String {
        edit.hasDNG ? "DNG RAW" : "Original"
    }

    private var metaLine: String {
        if let out = lastOutput {
            let size = ByteCountFormatter.string(fromByteCount: Int64(out.byteCount), countStyle: .file)
            return "\(out.width) × \(out.height) · \(size)"
        }
        if format == .raw {
            let size = (try? FileManager.default.attributesOfItem(atPath: edit.shot.dng.path)[.size] as? Int64)
                .map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return [rawLabel, size].compactMap { $0 }.joined(separator: " · ")
        }
        if let limit = resolution.maxLongEdge, let p = edit.preview {
            let longest = CGFloat(max(p.width, p.height))
            let scale = min(1, limit / max(longest, 1))
            let w = Int((CGFloat(p.width) * scale).rounded())
            let h = Int((CGFloat(p.height) * scale).rounded())
            return "\(w) × \(h) · \(format.rawValue)"
        }
        return "Full resolution · \(format.rawValue)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: Em.space4) {
                        // Header
                        HStack {
                            Text("Export Frame")
                                .font(Em.title)
                                .foregroundStyle(Em.ink)
                            Spacer()
                            EmCircleButton(symbol: "xmark", label: "Close export sheet") {
                                dismiss()
                            }
                        }
                        .padding(.top, Em.space2)

                        // Frame summary preview card
                        HStack(spacing: Em.space3) {
                            Group {
                                if let image = edit.preview {
                                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                                } else {
                                    Em.surfaceLowest
                                }
                            }
                            .frame(width: 64, height: 64)
                            .clipShape(.rect(cornerRadius: Em.radiusSm))

                            VStack(alignment: .leading, spacing: Em.space1) {
                                Text(frameLabel)
                                    .font(Em.headline)
                                    .foregroundStyle(Em.ink)
                                Text(metaLine)
                                    .emEdge(Em.amber)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(Em.space3)
                        .background(Em.surface, in: .rect(cornerRadius: Em.radiusLg))
                        .overlay(RoundedRectangle(cornerRadius: Em.radiusLg).strokeBorder(Em.line, lineWidth: 1))

                        // Format, Resolution, Border, Metadata card
                        VStack(spacing: 0) {
                            VStack(alignment: .leading, spacing: Em.space2) {
                                Text("Format").font(Em.label).foregroundStyle(Em.ink)
                                HStack(spacing: Em.space1) {
                                    ForEach(ExportFormat.allCases, id: \.self) { fmt in
                                        let on = format == fmt
                                        Button {
                                            withAnimation(.easeOut(duration: 0.12)) {
                                                format = fmt
                                                lastOutput = nil
                                            }
                                        } label: {
                                            Text(fmt == .raw ? rawLabel : fmt.rawValue)
                                                .font(Em.edge)
                                                .foregroundStyle(on ? Em.onAmber : Em.ink)
                                                .frame(maxWidth: .infinity, minHeight: 34)
                                                .background(on ? Em.amber : Em.surfaceRaised, in: .capsule)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(Em.space3)

                            divider

                            VStack(alignment: .leading, spacing: Em.space2) {
                                Text("Resolution").font(Em.label).foregroundStyle(Em.ink)
                                HStack(spacing: Em.space1) {
                                    ForEach(ExportResolution.allCases, id: \.self) { res in
                                        let on = resolution == res
                                        Button {
                                            withAnimation(.easeOut(duration: 0.12)) {
                                                resolution = res
                                                lastOutput = nil
                                            }
                                        } label: {
                                            Text(res.rawValue)
                                                .font(Em.labelSm.weight(.semibold))
                                                .foregroundStyle(on ? Em.onAmber : Em.ink)
                                                .frame(maxWidth: .infinity, minHeight: 34)
                                                .background(on ? Em.amber : Em.surfaceRaised, in: .capsule)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(format == .raw)
                                    }
                                }
                            }
                            .padding(Em.space3)
                            .opacity(format == .raw ? 0.45 : 1)

                            divider

                            Toggle(isOn: Binding(
                                get: { edit.recipe.edit.border != .none },
                                set: { on in
                                    lastOutput = nil
                                    edit.setEdit { $0.border = on ? .black : .none }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("35mm Film Border").font(Em.label).foregroundStyle(Em.ink)
                                    Text("Classic darkroom edge around frame").font(Em.labelSm).foregroundStyle(Em.inkMuted)
                                }
                            }
                            .tint(Em.amber)
                            .disabled(format == .raw)
                            .opacity(format == .raw ? 0.45 : 1)
                            .padding(Em.space3)

                            divider

                            Toggle(isOn: Binding(
                                get: { includeMetadata },
                                set: { includeMetadata = $0; lastOutput = nil }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("EXIF & Film Recipe").font(Em.label).foregroundStyle(Em.ink)
                                    Text("Embed camera EXIF, film stock, and lab recipe").font(Em.labelSm).foregroundStyle(Em.inkMuted)
                                }
                            }
                            .tint(Em.amber)
                            .disabled(format == .raw)
                            .opacity(format == .raw ? 0.45 : 1)
                            .padding(Em.space3)
                        }
                        .background(Em.surface, in: .rect(cornerRadius: Em.radiusLg))
                        .overlay(RoundedRectangle(cornerRadius: Em.radiusLg).strokeBorder(Em.line, lineWidth: 1))

                        // Quick share destinations
                        VStack(alignment: .leading, spacing: Em.space2) {
                            Text("SHARE TO")
                                .emEdge(Em.inkMuted)
                                .padding(.horizontal, Em.space1)

                            HStack(spacing: Em.space2) {
                                Button {
                                    Task { await prepareAndShare() }
                                } label: {
                                    shareTile(symbol: "square.and.arrow.up", title: "Share…", accent: true)
                                }
                                .buttonStyle(.plain)
                                .disabled(isExporting)

                                Button {
                                    Task { await saveInPlace() }
                                } label: {
                                    shareTile(symbol: "checkmark.circle", title: "Save Roll", accent: false)
                                }
                                .buttonStyle(.plain)
                                .disabled(isExporting)

                                Button {
                                    Task { await copyToClipboard() }
                                } label: {
                                    shareTile(symbol: "doc.on.doc", title: "Copy", accent: false)
                                }
                                .buttonStyle(.plain)
                                .disabled(isExporting || format == .raw)
                                .opacity(format == .raw ? 0.45 : 1)

                                if edit.hasChanges {
                                    Button {
                                        edit.revert()
                                        lastOutput = nil
                                        statusText = "Reverted edits"
                                    } label: {
                                        shareTile(symbol: "arrow.uturn.backward", title: "Revert", accent: false)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if let statusText {
                            Text(statusText)
                                .font(Em.callout)
                                .foregroundStyle(Em.amber)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                    .padding(.horizontal, Em.space4)
                    .padding(.bottom, Em.space4)
                }

                // Primary Export CTA
                VStack(spacing: 0) {
                    Em.line.opacity(0.6).frame(height: 1)
                    Button {
                        Task { await runPrimarySaveToPhotos() }
                    } label: {
                        HStack(spacing: Em.space2) {
                            if isExporting || edit.isSaving {
                                ProgressView().tint(Em.onAmber)
                            } else {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 16, weight: .semibold))
                            }
                            Text(statusText == "Saved to Photos" ? "Saved to Photos" : "Save to Photos")
                                .font(Em.label)
                        }
                        .foregroundStyle(Em.onAmber)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Em.amber, in: .capsule)
                    }
                    .buttonStyle(TactileScaleStyle())
                    .disabled(isExporting || edit.isSaving)
                    .padding(.horizontal, Em.space4)
                    .padding(.vertical, Em.space3)
                }
                .background(Em.bg)
            }
            .background(Em.bg.ignoresSafeArea())
            .foregroundStyle(Em.ink)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: Binding(
                get: { shareActivityURL.map(ShareItem.init) },
                set: { if $0 == nil { shareActivityURL = nil } }
            )) { item in
                ActivitySheet(url: item.url)
            }
        }
        .environment(\.colorScheme, .dark)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(Em.radiusXl)
        .presentationBackground(Em.bg)
    }

    private func shareTile(symbol: String, title: String, accent: Bool) -> some View {
        VStack(spacing: Em.space1) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(accent ? Em.amber : Em.ink)
            Text(title)
                .font(Em.labelSm.weight(.medium))
                .foregroundStyle(Em.ink)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 60)
        .background(Em.surface, in: .rect(cornerRadius: Em.radiusMd))
        .overlay(RoundedRectangle(cornerRadius: Em.radiusMd).strokeBorder(Em.line, lineWidth: 1))
    }

    private var divider: some View {
        Em.line.opacity(0.6).frame(height: 1)
    }

    private func renderSelected() async -> DevelopModel.ExportOutput? {
        if let lastOutput { return lastOutput }
        let output = await edit.exportFile(
            format: format.renderFormat,
            maxLongEdge: format == .raw ? nil : resolution.maxLongEdge,
            includeMetadata: includeMetadata
        )
        lastOutput = output
        return output
    }

    private func prepareAndShare() async {
        isExporting = true
        statusText = format == .raw ? nil : "Rendering \(format.rawValue)…"
        defer { isExporting = false }
        if let output = await renderSelected() {
            statusText = nil
            shareActivityURL = output.url
        } else {
            statusText = edit.message ?? "Export failed"
        }
    }

    private func saveInPlace() async {
        isExporting = true
        defer { isExporting = false }
        await edit.save()
        statusText = edit.message ?? "Saved"
    }

    private func copyToClipboard() async {
        isExporting = true
        statusText = "Rendering \(format.rawValue)…"
        defer { isExporting = false }
        if let output = await renderSelected(),
           let data = try? Data(contentsOf: output.url),
           let image = UIImage(data: data) {
            UIPasteboard.general.image = image
            statusText = "Copied to clipboard"
        } else {
            statusText = edit.message ?? "Copy failed"
        }
    }

    private func runPrimarySaveToPhotos() async {
        isExporting = true
        statusText = format == .raw ? "Saving original…" : "Rendering \(format.rawValue)…"
        defer { isExporting = false }

        if format != .raw {
            guard await EditFiles.canExport(
                needsSave: edit.isDirty,
                save: { await edit.save() },
                isCurrent: { !edit.isDirty && edit.shot.isDeveloped }
            ) else {
                statusText = edit.message ?? "Save failed"
                return
            }
        }

        guard let output = await renderSelected() else {
            statusText = edit.message ?? "Export failed"
            return
        }

        do {
            try await PhotoLibrary.add(
                jpeg: output.url,
                capturedAt: edit.recipe.capturedAt,
                uniformTypeIdentifier: output.utTypeIdentifier
            )
            statusText = "Saved to Photos"
        } catch {
            statusText = error.localizedDescription
        }
    }
}

private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
