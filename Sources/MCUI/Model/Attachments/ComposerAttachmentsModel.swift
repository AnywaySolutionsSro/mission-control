import Foundation
import MCClient
import MCProtocol
import Observation

/// The composer's attachments per session, their uploads, and the ones already sent (the
/// conversation shows those as thumbnails in the user's bubble, from the client's copy).
@MainActor
@Observable
public final class ComposerAttachmentsModel {
    /// What a send that finished uploading hands on: every host path, in order.
    public typealias Completion = @MainActor ([String]) -> Void

    /// Attachments waiting in each session's composer, in the order they were added.
    public internal(set) var drafts: [String: [ComposerAttachment]] = [:]
    /// Sent attachments by host path.
    public internal(set) var sent: [String: ComposerAttachment] = [:]
    /// Sessions whose attachments are uploading.
    public internal(set) var uploading: Set<String> = []

    @ObservationIgnored let uploader: AttachmentUploader
    /// The client's copies (0700); swept after `retention`.
    @ObservationIgnored let folder: URL
    @ObservationIgnored var tasks: [String: Task<Void, Never>] = [:]
    static let retention: TimeInterval = 7 * 24 * 60 * 60

    /// `<temporary directory>/mc-attachments-<uid>`.
    public static var defaultFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mc-attachments-\(getuid())", isDirectory: true)
    }

    public init(
        folder: URL = ComposerAttachmentsModel.defaultFolder, timing: AttachmentUploader.Timing = .init(),
        now: Date = Date(), send: @escaping @MainActor @Sendable (ClientMessage) -> Void
    ) {
        self.folder = folder
        uploader = AttachmentUploader(timing: timing) { message in
            await MainActor.run { send(message) }
        }
        Self.sweep(folder, now: now)
    }

    /// Deletes the client's copies older than `retention`.
    static func sweep(_ folder: URL, now: Date) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        for file in files {
            guard let modified = try? file.resourceValues(forKeys: keys).contentModificationDate,
                  now.timeIntervalSince(modified) > retention
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Host messages

    public func apply(_ message: ServerMessage) {
        let uploader = uploader
        Task { await uploader.receive(message) }
    }

    // MARK: Drafts

    public func attachments(for sessionId: String) -> [ComposerAttachment] {
        drafts[sessionId] ?? []
    }

    public func hasAttachments(_ sessionId: String) -> Bool {
        !attachments(for: sessionId).isEmpty
    }

    /// Adds what fits under `AttachmentLimits.maxPerMessage`; returns a notice when some did not.
    @discardableResult
    public func add(_ candidates: [AttachmentCandidate], to sessionId: String) -> String? {
        let current = attachments(for: sessionId)
        let room = max(AttachmentLimits.maxPerMessage - current.count, 0)
        let taken = candidates.prefix(room).map { AttachmentIntake.make($0, in: folder) }
        if !taken.isEmpty {
            drafts[sessionId] = current + taken
        }
        return candidates.count > room ? Self.limitNotice : nil
    }

    static let limitNotice = "Up to \(AttachmentLimits.maxPerMessage) attachments per message."

    public func remove(_ id: UUID, from sessionId: String) {
        guard !uploading.contains(sessionId) else { return }
        let kept = attachments(for: sessionId).filter { $0.id != id }
        // The last one gone leaves no empty list behind.
        drafts[sessionId] = kept.isEmpty ? nil : kept
    }

    /// Something in the composer cannot be sent until the user removes it.
    public func isBlocked(_ sessionId: String) -> Bool {
        attachments(for: sessionId).contains(where: \.isRefused)
    }

    // MARK: Uploading

    /// Uploads every attachment not uploaded yet, one after the other, then calls `completion`
    /// with every host path. A failure stops there: that chip says why, and Send tries again.
    public func upload(_ sessionId: String, completion: @escaping Completion) {
        guard !uploading.contains(sessionId), hasAttachments(sessionId), !isBlocked(sessionId) else { return }
        uploading.insert(sessionId)
        tasks[sessionId] = Task { [weak self] in
            await self?.run(sessionId, completion: completion)
        }
    }

    private func run(_ sessionId: String, completion: Completion) async {
        defer {
            uploading.remove(sessionId)
            tasks[sessionId] = nil
        }
        for attachment in attachments(for: sessionId) where attachment.hostPath == nil {
            guard await upload(attachment, sessionId: sessionId) else { return }
        }
        completion(attachments(for: sessionId).compactMap(\.hostPath))
    }

    /// True once the host stored it.
    private func upload(_ attachment: ComposerAttachment, sessionId: String) async -> Bool {
        update(attachment.id, in: sessionId, to: .uploading(0))
        let state: ComposerAttachment.State
        do {
            let data = try Data(contentsOf: attachment.localURL)
            let uploader = uploader
            let stored = try await uploader.upload(data, name: attachment.name, sessionId: sessionId) { share in
                Task { @MainActor [weak self] in self?.progress(attachment.id, in: sessionId, share) }
            }
            state = .uploaded(path: stored.path)
        } catch {
            state = Self.failure(error)
        }
        update(attachment.id, in: sessionId, to: state)
        return state.isUploaded
    }

    /// A progress report, unless the upload already finished.
    func progress(_ id: UUID, in sessionId: String, _ share: Double) {
        guard case .uploading = attachments(for: sessionId).first(where: { $0.id == id })?.state else { return }
        update(id, in: sessionId, to: .uploading(share))
    }

    private func update(_ id: UUID, in sessionId: String, to state: ComposerAttachment.State) {
        drafts[sessionId] = attachments(for: sessionId).map { item in
            guard item.id == id else { return item }
            var changed = item
            changed.state = state
            return changed
        }
    }

    /// What a failed upload's chip says. A refusal of the file itself cannot be retried.
    static func failure(_ error: any Error) -> ComposerAttachment.State {
        guard case AttachmentUploadError.host(let code, let message)? = error as? AttachmentUploadError else {
            return .failed("Upload failed. Send to try again")
        }
        switch code {
        case .tooLarge, .unsupported, .notDecodable:
            return .refused(CardText.plain(message, maxLength: AppModel.Limits.summary))
        default:
            return .failed("Upload failed. Send to try again")
        }
    }

    /// Marks every waiting attachment failed (the Studio is not reachable).
    public func failAll(_ sessionId: String, reason: String) {
        for attachment in attachments(for: sessionId) where attachment.hostPath == nil && !attachment.isRefused {
            update(attachment.id, in: sessionId, to: .failed(reason))
        }
    }

    /// The message went out: its attachments move to `sent`, and the composer is empty again.
    public func finishSend(_ sessionId: String) {
        for attachment in attachments(for: sessionId) {
            if let path = attachment.hostPath { sent[path] = attachment }
        }
        drafts[sessionId] = nil
    }

    /// Forgets the drafts and uploads of sessions that are gone.
    public func prune(keeping live: Set<String>) {
        for id in Set(drafts.keys).union(tasks.keys) where !live.contains(id) {
            tasks[id]?.cancel()
            tasks[id] = nil
            drafts[id] = nil
            uploading.remove(id)
        }
    }
}

extension ComposerAttachment.State {
    var isUploaded: Bool {
        if case .uploaded = self { return true }
        return false
    }
}
