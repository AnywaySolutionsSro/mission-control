import Darwin
import Foundation
import MCProtocol

/// Where one session's artifacts may come from (A2): its project, and its own Claude Code
/// scratchpad, plus the paths its agent mentioned (read only when the session is listed).
public struct ArtifactRoots: Sendable {
    public let project: String
    /// The session's Claude Code transcript (`…/<project>/<session id>.jsonl`), which names
    /// its scratchpad; nil for other agents.
    public let transcript: String?
    /// The paths the agent's messages mention, newest message first.
    public let mentions: @Sendable () async -> [String]

    public init(project: String, transcript: String? = nil, mentions: @escaping @Sendable () async -> [String] = { [] }) {
        self.project = project
        self.transcript = transcript
        self.mentions = mentions
    }
}

/// Claude Code's per-session scratchpad: `/private/tmp/claude-<uid>/<project>/<session id>/scratchpad`,
/// `<project>` and `<session id>` being the transcript's folder and name. The only place
/// outside the project artifacts are served from, and only for that exact session.
enum ClaudeScratchpad {
    static func defaultBase(uid: uid_t = getuid()) -> String {
        "/private/tmp/claude-\(uid)"
    }

    /// The scratchpad of the session whose transcript is `transcript`, when the base, its
    /// project folder, the session folder and the scratchpad are each a real directory (not
    /// a symlink) owned by `uid`; else nil.
    static func root(transcript: String?, base: String, uid: uid_t) -> String? {
        guard let transcript else { return nil }
        let file = URL(fileURLWithPath: transcript)
        let sessionId = file.deletingPathExtension().lastPathComponent
        guard UUID(uuidString: sessionId) != nil else { return nil }
        let project = base + "/" + file.deletingLastPathComponent().lastPathComponent
        let chain = [base, project, project + "/" + sessionId, project + "/" + sessionId + "/scratchpad"]
        return chain.allSatisfy { isOwnedDirectory($0, uid: uid) } ? chain[3] : nil
    }

    static func isOwnedDirectory(_ path: String, uid: uid_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == uid
    }
}

/// Maps a mentioned path to a root and a path relative to it. Anything outside the project
/// and the scratchpad is dropped; what is kept is still checked by `ArtifactScope`.
enum ArtifactMentions {
    /// Mentions listed per session, newest first.
    static let maxListed = 64

    static func locate(_ mention: String, project: String, scratchpad: String?, home: String) -> (ArtifactRoot, String)? {
        let absolute = mention.hasPrefix("~/") ? home + mention.dropFirst() : mention
        guard absolute.hasPrefix("/") else { return (.project, mention) }
        if let path = relative(absolute, to: project) { return (.project, path) }
        if let scratchpad, let path = relative(absolute, to: scratchpad) { return (.scratchpad, path) }
        return nil
    }

    static func relative(_ path: String, to root: String) -> String? {
        aliases(root).first { path.hasPrefix($0 + "/") }.map { String(path.dropFirst($0.count + 1)) }
    }

    /// The root as written, its real path, and each without a leading `/private`
    /// (`/tmp` and `/var` are links into it).
    static func aliases(_ root: String) -> [String] {
        let forms = [root, TranscriptTailer.realPath(root) ?? root]
        return forms + forms.filter { $0.hasPrefix("/private/") }.map { String($0.dropFirst("/private".count)) }
    }
}
