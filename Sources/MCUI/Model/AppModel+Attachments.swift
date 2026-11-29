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
        guard let id = selection.sessionId else { return }
        addComposerAttachments(candidates, to: id)
    }

    /// Attaches to `sessionId`'s composer: the composer that took the paste or drop names
    /// its session, since a drop loads in the background and the selection may move on
    /// meanwhile (W4-FIX bug 2).
    public func addComposerAttachments(_ candidates: [AttachmentCandidate], to sessionId: String) {
        guard !candidates.isEmpty else { return }
        if let notice = attachments.add(candidates, to: sessionId) {
            showToast(.info, notice)
        }
    }

    public func removeComposerAttachment(_ attachmentId: UUID) {
        guard let id = selection.sessionId else { return }
        removeComposerAttachment(attachmentId, from: id)
    }

    public func removeComposerAttachment(_ attachmentId: UUID, from sessionId: String) {
        attachments.remove(attachmentId, from: sessionId)
    }

    /// Uploads, then sends the draft (as it was when Send was pressed) with the paths.
    /// Attachments need the live link: they are not queued while it is coming back.
    func sendComposerWithAttachments(_ sessionId: String) {
        guard !attachments.isBlocked(sessionId) else { return }
        guard connection == .connected else {
            attachments.failAll(sessionId, reason: Self.attachmentsOfflineReason)
            // Attachments already uploaded (a send refused earlier) show no failure: say why here.
            if attachments.attachments(for: sessionId).allSatisfy({ $0.hostPath != nil }) {
                showToast(.error, Self.attachmentsOfflineReason)
            }
            return
        }
        let draft = composerDraft(for: sessionId)
        let mentions = draftMentions(for: sessionId)
        attachments.upload(sessionId) { [weak self] paths in
            self?.finishAttachmentSend(sessionId, draft: draft, paths: paths, mentions: mentions)
        }
    }

    /// Sends the draft with the attachments' paths, its mentions, and an image mention for
    /// each image stored inside the session's folder (`DraftMentions.images`).
    func finishAttachmentSend(_ sessionId: String, draft: String, paths: [String], mentions: [Mention] = []) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
        let images = DraftMentions.images(from: attachments.attachments(for: sessionId), in: session.projectPath, sessionId: sessionId)
        // Refused (a full offline queue): the draft and the uploaded attachments stay, and
        // the next Send tries again without uploading them twice.
        guard sendText(sessionId: sessionId, text: AttachmentPrompt.text(draft, paths: paths), mentions: mentions + images)
        else { return }
        attachments.finishSend(sessionId)
        // Text typed while the upload ran stays in the composer.
        if composerDraft(for: sessionId) == draft {
            clearDraft(for: sessionId)
        }
        // The history keeps what was typed, without the host paths added for the attachments.
        recordSent(draft.trimmingCharacters(in: .whitespacesAndNewlines), in: sessionId)
        // The upload may finish after the user opened another session: only this one jumps.
        conversationJumpedToLatest(in: sessionId)
    }

    /// The sent attachments the conversation can show as thumbnails, by host path.
    public var sentAttachments: [String: ComposerAttachment] { attachments.sent }
}
