import Foundation
import MCProtocol

/// The selected session's composer attachments: adding (paste, drop, the paperclip),
/// removing, and sending — every attachment is uploaded first, then the message goes out
/// with each host path on its own line.
extension AppModel {
    static let attachmentsOfflineReason = "Not connected. Send again when the Studio is back"

    /// The attachments in the selected session's composer.
    public var composerAttachments: [ComposerAttachment] {
        selection.sessionId.map(attachments.attachments(for:)) ?? []
    }

    /// The selected session's attachments are uploading.
    public var isUploadingAttachments: Bool {
        selection.sessionId.map(attachments.uploading.contains) ?? false
    }

    public func addComposerAttachments(_ candidates: [AttachmentCandidate]) {
        guard let id = selection.sessionId, !candidates.isEmpty else { return }
        if let notice = attachments.add(candidates, to: id) {
            showToast(.info, notice)
        }
    }

    public func removeComposerAttachment(_ attachmentId: UUID) {
        guard let id = selection.sessionId else { return }
        attachments.remove(attachmentId, from: id)
    }

    /// Uploads, then sends the draft (as it was when Send was pressed) with the paths.
    /// Attachments need the live link: they are not queued while it is coming back.
    func sendComposerWithAttachments(_ sessionId: String) {
        guard !attachments.isBlocked(sessionId) else { return }
        guard connection == .connected else {
            attachments.failAll(sessionId, reason: Self.attachmentsOfflineReason)
            return
        }
        let draft = composerDrafts[sessionId] ?? ""
        attachments.upload(sessionId) { [weak self] paths in
            self?.finishAttachmentSend(sessionId, draft: draft, paths: paths)
        }
    }

    func finishAttachmentSend(_ sessionId: String, draft: String, paths: [String]) {
        guard sessions.contains(where: { $0.id == sessionId }) else { return }
        sendText(sessionId: sessionId, text: AttachmentPrompt.text(draft, paths: paths))
        attachments.finishSend(sessionId)
        // Text typed while the upload ran stays in the composer.
        if composerDrafts[sessionId] == draft {
            composerDrafts[sessionId] = nil
        }
        conversationJumpedToLatest()
    }

    /// The sent attachments the conversation can show as thumbnails, by host path.
    public var sentAttachments: [String: ComposerAttachment] { attachments.sent }
}
