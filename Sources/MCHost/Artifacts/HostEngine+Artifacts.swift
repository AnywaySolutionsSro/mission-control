import Foundation
import MCProtocol

/// Session artifacts (spec §7a): the engine finds the session's project and hands the
/// request to `ArtifactService`, naming the client so rate limits and packed downloads are
/// per connection.
extension HostEngine {
    /// `handle(_:from:)` for a caller known only by its id: artifact requests are answered
    /// for `client`. A control connection passes its `TimelineClient`, whose id is the same
    /// (`handle(_:from:)` comes here for artifact requests).
    public func handle(_ message: ClientMessage, client: UUID) async -> [ServerMessage] {
        if let replies = await artifactReplies(message, client: client) { return replies }
        return await handle(message)
    }

    /// Deletes what `client` prepared or was uploading; called when its connection ends.
    public func clientDisconnected(_ client: UUID) async {
        await artifacts.disconnected(client)
        await attachments?.disconnected(client)
    }

    /// Nil for a message that is not about artifacts.
    func artifactReplies(_ message: ClientMessage, client: UUID) async -> [ServerMessage]? {
        let service = artifacts
        switch message {
        case .listArtifacts(let sessionId):
            return await inProject(sessionId) { await service.list(sessionId: sessionId, projectPath: $0) }
        case .pinArtifact(let sessionId, let path):
            return await inProject(sessionId) { await service.pin(sessionId: sessionId, projectPath: $0, relativePath: path) }
        case .unpinArtifact(let sessionId, let path):
            return await inProject(sessionId) { await service.unpin(sessionId: sessionId, projectPath: $0, relativePath: path) }
        case .readArtifactChunk(let sessionId, let artifactId, let offset, let length):
            return await inProject(sessionId) {
                await service.readChunk(
                    client: client, sessionId: sessionId, projectPath: $0, artifactId: artifactId, offset: offset, length: length)
            }
        case .prepareArtifactDownload(let sessionId, let artifactId):
            return await inProject(sessionId) {
                await service.prepare(client: client, sessionId: sessionId, projectPath: $0, artifactId: artifactId)
            }
        case .readDownloadChunk(let downloadId, let offset, let length):
            return await service.readDownload(client: client, downloadId: downloadId, offset: offset, length: length)
        case .releaseArtifactDownload(let downloadId):
            await service.release(client: client, downloadId: downloadId)
            return []
        default:
            return nil
        }
    }

    /// Runs `body` with the folder a known session works in: its worktree when it has one,
    /// else its project.
    private func inProject(_ sessionId: String, _ body: (String) async -> [ServerMessage]) async -> [ServerMessage] {
        guard let found = try? session(sessionId) else { return [.error("unknown session")] }
        return await body(checkoutRoot(of: found).path)
    }

    // MARK: - Test hooks

    func useArtifacts(_ service: ArtifactService) {
        artifacts = service
    }
}

extension ClientMessage {
    /// Answered without holding up the connection's next request (packing a bundle).
    var answersInBackground: Bool {
        if case .prepareArtifactDownload = self { return true }
        return false
    }
}
