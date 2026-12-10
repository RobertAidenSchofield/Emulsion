import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Emulsion inside the Photos app's Edit screen (Edit › ⋯ › Emulsion).
///
/// Photos hands over the photo; Emulsion renders it on a film and returns a JPEG plus the
/// settings as adjustment data. Photos keeps the original, and because `canHandle` accepts
/// our adjustment data, reopening the edit restores the film and sliders.
@MainActor
final class PhotoEditingViewController: UIViewController, PHContentEditingController {
    private var input: PHContentEditingInput?
    private var editor: PhotoEditorModel?

    func canHandle(_ adjustmentData: PHAdjustmentData) -> Bool {
        (adjustmentData.formatIdentifier == FilmEdit.formatIdentifier
            || FilmEdit.legacyFormatIdentifiers.contains(adjustmentData.formatIdentifier))
            && adjustmentData.formatVersion == FilmEdit.formatVersion
    }

    func startContentEditing(with contentEditingInput: PHContentEditingInput, placeholderImage: UIImage) {
        input = contentEditingInput
        guard let url = contentEditingInput.fullSizeImageURL else { return }
        let saved = contentEditingInput.adjustmentData
            .flatMap { canHandle($0) ? try? JSONDecoder().decode(FilmEdit.self, from: $0.data) : nil }
        let editor = PhotoEditorModel(source: .image(url, orientation: contentEditingInput.fullSizeImageOrientation),
                                      edit: saved, placeholder: placeholderImage.cgImage)
        self.editor = editor

        let host = UIHostingController(rootView: PhotoEditorView(model: editor))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        editor.requestPreview(immediately: true)
    }

    func finishContentEditing(completionHandler: @escaping (PHContentEditingOutput?) -> Void) {
        guard let input, let editor else { completionHandler(nil); return }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let done = UncheckedCompletion(handler: completionHandler)
        Task {
            do {
                try await editor.render(into: output)
                done.handler(output)
            } catch {
                done.handler(nil)
            }
        }
    }

    var shouldShowCancelConfirmation: Bool { editor?.isDirty ?? false }

    func cancelContentEditing() { editor?.release() }
}

/// Photos calls the completion from any thread; it is safe to call once from our task.
private struct UncheckedCompletion: @unchecked Sendable {
    let handler: (PHContentEditingOutput?) -> Void
}
