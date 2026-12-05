import Foundation
import MCCore
import MCProtocol

/// What the supervisor's review tools may ask the engine about a session's work. Reads only,
/// and only through the services the app's own Review and Artifacts panels use, so the
/// supervisor sees no more than the user does there, and usually less.
///
/// Unlike the supervisor's own git facade (`SupervisorGitReading`), these reads do look at a
/// session's working tree and index: uncommitted work is what the review exists to show.
/// They run through `ChangeReview` and `ArtifactLister`, which start git with
/// `GitHardening`, and through `ArtifactService`, which confines every file it serves.
extension HostEngine {
    /// The artifact kinds whose text the supervisor may read. A folder is never one of them
    /// (`ArtifactKind.classify` gives a folder a bundle or archive kind, or `.other`).
    static let supervisorTextKinds: Set<ArtifactKind> = [.markdown, .text, .html]

    /// The change list of a session the host runs, as the review answers it (its `error`
    /// says why there is none); nil for any other id.
    public func supervisorChanges(sessionId: String, base: ReviewBase) async -> ChangeList? {
        guard case .changes(let list)? = await handleReview(.listChanges(sessionId: sessionId, base: base)).first else { return nil }
        return list
    }

    /// One file's diff for a session the host runs, as the review answers it (its `refusal`
    /// says why it is not shown); nil for any other id.
    public func supervisorFileDiff(sessionId: String, path: String, base: ReviewBase) async -> FileDiff? {
        guard case .fileDiff(let diff)? = await handleReview(.fileDiff(sessionId: sessionId, path: path, base: base)).first
        else { return nil }
        return diff
    }

    /// The whole text of one artifact of a session the host runs, or nil. It is read only
    /// when `relativePath` has no component that looks like a secret, is exactly a path the
    /// session's artifact listing holds, names a file of a text kind, and the file is UTF-8
    /// that `ArtifactService` serves whole in one chunk of at most `maxBytes` bytes (and at
    /// most `ArtifactLimits.maxChunkBytes`).
    public func supervisorArtifactText(sessionId: String, relativePath: String, maxBytes: Int) async -> String? {
        guard maxBytes > 0, relativePath.utf8.count <= ArtifactLimits.maxPathBytes,
              !SensitiveNames.isSensitive(path: relativePath),
              let item = await supervisorArtifacts(sessionId: sessionId)?.first(where: { $0.relativePath == relativePath }),
              Self.supervisorTextKinds.contains(item.kind)
        else { return nil }
        let read = ClientMessage.readArtifactChunk(
            sessionId: sessionId, artifactId: item.id, offset: 0, length: min(maxBytes, ArtifactLimits.maxChunkBytes))
        // `eof` on the first chunk: the file fits. Anything else (more to read, a refusal, a
        // rate limit) is no text.
        guard case .artifactChunk(_, _, let data, true)? = await artifactReplies(read, client: ArtifactService.sharedClient)?.first
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
