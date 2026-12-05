import Foundation
import MCProtocol

/// The files a session reads: the images a message names and the conversation's
/// transcript. A session holds one, so a test can put a slow reader in its place.
struct ClaudeFiles: Sendable {
    var images: @Sendable (_ mentions: [Mention], _ folder: String, _ uploads: String?) -> Result<[ClaudeImage], ClaudeAttachments.Refusal>
    var history: @Sendable (_ conversationId: String, _ cwd: String, _ projects: URL) -> [TimelineItem]

    static let real = ClaudeFiles(
        images: { ClaudeAttachments.images($0, folder: $1, uploads: $2) },
        history: { ClaudeHistory.read(conversationId: $0, cwd: $1, projects: $2) })
}

/// The `@` picker's file search, image attachments and the conversation's history. Each file
/// read runs off the session's executor and is bounded in real time.
extension ClaudeSession {
    static let maxQueryBytes = 256

    func use(_ files: ClaudeFiles) {
        self.files = files
    }

    /// `read`'s value from a task of its own, or nil once `limit` of real time has passed.
    static func offActor<Value: Sendable>(within limit: Duration, _ read: @escaping @Sendable () -> Value) async -> Value? {
        if case .finished(let value) = await BoundedWork.run(within: limit, { read() }) { value } else { nil }
    }

    // MARK: File search

    /// The CLI's own `@` completion for `query`: paths under the session's folder. An answer
    /// that names the folder its paths are relative to is taken only when that is the
    /// session's folder, its real path, or the folder the agent said it works in with its
    /// last `system/init`.
    public func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] {
        try requireRunning()
        guard query.isEmpty || Self.isSendable(query, maxLength: Self.maxQueryBytes), query.utf8.count <= Self.maxQueryBytes
        else { throw .refused("query") }
        let reply = try await control(.fileSuggestions(query))
        let folder = spec.workingDirectory.path
        // Resolved once: the folder does not move while the session runs.
        let real = realFolder ?? TranscriptTailer.realPath(folder) ?? folder
        realFolder = real
        return try readable(ClaudeReplies.fileMatches(reply, folders: Set([folder, real] + (mapper.lastCwd.map { [$0] } ?? []))))
    }

    // MARK: Images

    /// The image mentions of a message as content blocks. Throws `refused(<why>)` for the
    /// first that may not be attached, and `refused("image unreadable")` when the read took
    /// longer than `writeTimeout`.
    func attachments(_ mentions: [Mention]) async throws(AgentFailure) -> [ClaudeImage] {
        guard mentions.contains(where: { $0.kind == .image }) else { return [] }
        let (folder, uploads) = (spec.workingDirectory.path, spec.uploadFolder?.path)
        switch await Self.offActor(within: writeTimeout, { [files] in files.images(mentions, folder, uploads) }) {
        case .success(let images)?: return images
        case .failure(let refusal)?: throw .refused(refusal.rawValue)
        case nil: throw .refused(ClaudeAttachments.Refusal.unreadable.rawValue)
        }
    }

    // MARK: History

    /// The conversation as the CLI's transcript has it (`ClaudeHistory`), read once. The
    /// conversation is the one the process last named; before that, the one that was
    /// launched, and for a fork its source up to the fork's point. Works for a session that
    /// has ended. Throws `unsupported` when the session's environment names no place the
    /// transcripts could be, and `timedOut("history")` when the read took longer than the
    /// session's request timeout, in real time.
    public func history() async throws(AgentFailure) -> [TimelineItem] {
        guard let projects = ClaudeHistory.projects(environment: spec.environment) else { throw .unsupported("history") }
        let launched: (id: String, cut: String?) = switch spec.conversation {
        case .new(let id), .resume(let id): (id, nil)
        case .fork(let id, let at): (id, at)
        }
        let source = mapper.conversation.map { (id: $0, cut: String?.none) } ?? launched
        let cwd = spec.workingDirectory.path
        let read = await Self.offActor(within: requestTimeout) { [files] in files.history(source.id, cwd, projects) }
        guard let items = read else { throw .timedOut("history") }
        return ClaudeHistory.cut(items, after: source.cut, at: clock())
    }
}
