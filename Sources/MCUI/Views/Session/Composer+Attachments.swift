import AppKit
import SwiftUI

/// The composer's attachment intents: paste (⌘V of a screenshot or of files copied in
/// Finder), drop, the paperclip's file picker, and a chip's ×.
extension Composer {
    func removeAttachment(_ id: UUID) {
        attachmentActions?.remove(id)
    }

    /// The paperclip: opens the file picker.
    func pickFiles() {
        isPickingFiles = true
    }

    /// The file picker's answer: every chosen file is attached (a cancel attaches nothing).
    func picked(_ result: Result<[URL], any Error>) {
        guard case .success(let urls) = result, !urls.isEmpty else { return }
        attachmentActions?.add(urls.map(AttachmentCandidate.file))
    }

    /// Items dropped on the composer, outside the text view. The items load in the background;
    /// true when some might be attachments.
    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let actions = attachmentActions, isEnabled, !providers.isEmpty else { return false }
        Task { @MainActor in
            let candidates = await AttachmentDrop.candidates(from: providers)
            if !candidates.isEmpty {
                actions.add(candidates)
            }
        }
        return true
    }

    /// The editor's paste and drop handler; nil keeps plain text (no attachment actions).
    var pasteboardHandler: ((NSPasteboard) -> Bool)? {
        guard attachmentActions != nil else { return nil }
        return takePasteboard
    }

    /// A paste or a drop on the text view: true when the pasteboard held attachments (they
    /// are taken and nothing is inserted as text).
    func takePasteboard(_ pasteboard: NSPasteboard) -> Bool {
        guard let actions = attachmentActions, isEnabled else { return false }
        let candidates = AttachmentPasteboard.candidates(in: pasteboard)
        guard !candidates.isEmpty else { return false }
        actions.add(candidates)
        return true
    }
}
