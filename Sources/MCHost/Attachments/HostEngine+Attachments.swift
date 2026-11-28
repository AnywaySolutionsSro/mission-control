import Foundation
import MCProtocol

/// Composer attachments: the engine checks the session is known and hands the upload to
/// `AttachmentService`, naming the connection that owns it. A session's attachments go
/// with the session (`remove`), and old folders are swept by `maintain()`.
extension HostEngine {
    /// The service, made on first use under the host's root.
    var attachmentService: AttachmentService {
        if let attachments { return attachments }
        let service = AttachmentService(.init(root: paths.root.appendingPathComponent("attachments"), clock: clock))
        attachments = service
        return service
    }

    /// The replies to an attachment message from `client`.
    func attachmentReplies(_ message: ClientMessage, client: UUID) async -> [ServerMessage] {
        let service = attachmentService
        switch message {
        case .beginAttachment(let uploadId, let sessionId, let name, let size, let sha256):
            guard (try? session(sessionId)) != nil else {
                return [AttachmentService.error(uploadId, .unknownSession, "The session was not found.")]
            }
            return await service.begin(
                client: client, uploadId: uploadId, sessionId: sessionId, name: name, sizeBytes: size, sha256: sha256)
        case .attachmentChunk(let uploadId, let index, let data):
            return await service.chunk(client: client, uploadId: uploadId, index: index, data: data)
        case .endAttachment(let uploadId):
            return await service.end(client: client, uploadId: uploadId)
        case .cancelAttachment(let uploadId):
            await service.cancel(client: client, uploadId: uploadId)
            return []
        default:
            return []
        }
    }

    /// A removed session's attachments are deleted with it.
    func removeAttachments(of sessionId: String) async {
        await attachmentService.removeSession(sessionId)
    }

    /// Sweeps old folders and those of sessions that are gone, at most once per interval.
    func sweepAttachmentsIfDue() async {
        guard let live = try? Set(store.sessions().map(\.id)) else { return }
        await attachmentService.sweepIfDue(keeping: live)
    }

    // MARK: - Test hooks

    func useAttachments(_ service: AttachmentService) {
        attachments = service
    }
}
