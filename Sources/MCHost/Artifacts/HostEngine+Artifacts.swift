import Foundation
import MCProtocol

/// Session artifacts (spec §7a): the engine finds the session's project and hands the
/// request to `ArtifactService`, naming the client so rate limits and packed downloads are
/// per connection.
extension HostEngine {
    /// The artifact requests of a caller known only by its id, answered for `client`.
    /// `handle(_:client: ClientOutbox?)` comes here only after its presence and notes checks;
    /// nothing else in the app calls it. Any other message is refused here, never handled
    /// without those checks.
    public func handle(_ message: ClientMessage, client: UUID) async -> [ServerMessage] {
        await artifactReplies(message, client: client) ?? [.error(ControlServer.unsupportedMessage)]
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
            return await inProject(sessionId) { await service.list(sessionId: sessionId, roots: $0) }
        case .pinArtifact(let sessionId, let path):
            return await inProject(sessionId) { await service.pin(sessionId: sessionId, roots: $0, relativePath: path) }
        case .unpinArtifact(let sessionId, let path):
            return await inProject(sessionId) { await service.unpin(sessionId: sessionId, roots: $0, relativePath: path) }
        case .readArtifactChunk(let sessionId, let artifactId, let offset, let length):
            return await inProject(sessionId) {
                await service.readChunk(
                    client: client, sessionId: sessionId, roots: $0, artifactId: artifactId, offset: offset, length: length)
            }
        case .prepareArtifactDownload(let sessionId, let artifactId):
            return await inProject(sessionId) {
                await service.prepare(client: client, sessionId: sessionId, roots: $0, artifactId: artifactId)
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

    /// Runs `body` with where a known session's artifacts may come from: the folder it works
    /// in (its worktree when it has one, else its project), its Claude Code transcript (which
    /// names its scratchpad) and the paths its agent's latest messages mention.
    private func inProject(_ sessionId: String, _ body: (ArtifactRoots) async -> [ServerMessage]) async -> [ServerMessage] {
        guard let found = try? session(sessionId) else { return [.error(HostErrorText.unknownSession)] }
        return await body(artifactRoots(of: found))
    }

    /// Messages read for mentioned paths, newest last.
    static let mentionExcerpts = 200
    static let agentExcerptPrefix = "Agent: "

    func artifactRoots(of session: SessionInfo) -> ArtifactRoots {
        let timeline = timeline
        let transcript = session.agent == .claude ? claudeTranscript(of: session) : nil
        return ArtifactRoots(project: checkoutRoot(of: session).path, transcript: transcript) {
            let excerpts = await timeline?.excerpts(of: session, limit: Self.mentionExcerpts) ?? []
            return excerpts.reversed()
                .filter { $0.hasPrefix(Self.agentExcerptPrefix) }
                .flatMap { MentionedPaths.extract(from: String($0.dropFirst(Self.agentExcerptPrefix.count))) }
        }
    }

    /// Where Claude Code writes the session's conversation: named after the conversation
    /// the session is bound to (its own id until then), under the folder it runs in.
    private func claudeTranscript(of session: SessionInfo) -> String? {
        guard let agentHome else { return nil }
        let conversation = storedLaunch(session.id).conversationId ?? session.id
        return ClaudeTranscriptPath.resolve(cwd: checkoutRoot(of: session).path, sessionId: conversation, home: agentHome)?.path
    }

    // MARK: - Test hooks

    func useArtifacts(_ service: ArtifactService) {
        artifacts = service
    }
}

extension ClientMessage {
    /// Answered without holding up the connection's next request: packing a bundle, or a
    /// usage check or a folder-trust probe that starts an agent.
    var answersInBackground: Bool {
        switch self {
        case .prepareArtifactDownload, .refreshUsage, .readFolderTrust, .trustFolder: true
        default: false
        }
    }
}
