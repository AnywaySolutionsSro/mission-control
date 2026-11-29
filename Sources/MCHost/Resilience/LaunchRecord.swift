import Foundation
import MCProtocol

/// How a session was launched and which agent conversation it holds: everything a resume
/// must repeat (`ResumeCommand`). Kept host-side only; never sent to clients.
public struct LaunchRecord: Codable, Equatable, Sendable {
    static let maxIdBytes = 128
    static let maxOptionBytes = 64
    static let maxExtraArguments = 32
    static let maxArgumentBytes = 1_024

    public let sessionId: String
    public let agent: AgentKind
    /// Claude's session id or Codex's thread id; nil until the host learns it.
    public let conversationId: String?
    public let model: String?
    public let effort: String?
    /// The folder the agent ran in (the project, or its worktree).
    public let workingDirectory: String
    /// Launch arguments a resume must pass again (Codex `-c hooks.…`, `--add-dir …`).
    public let extraArguments: [String]

    public init(
        sessionId: String,
        agent: AgentKind,
        conversationId: String?,
        model: String? = nil,
        effort: String? = nil,
        workingDirectory: String,
        extraArguments: [String] = []
    ) {
        self.sessionId = sessionId
        self.agent = agent
        self.conversationId = conversationId
        self.model = model
        self.effort = effort
        self.workingDirectory = workingDirectory
        self.extraArguments = extraArguments
    }

    /// The record of a session started before launches were recorded: Claude, in its project.
    static func assumed(for session: SessionInfo) -> LaunchRecord {
        LaunchRecord(sessionId: session.id, agent: .claude, conversationId: nil, workingDirectory: session.projectPath)
    }

    func with(conversationId: String) -> LaunchRecord {
        LaunchRecord(
            sessionId: sessionId, agent: agent, conversationId: conversationId, model: model, effort: effort,
            workingDirectory: workingDirectory, extraArguments: extraArguments
        )
    }

    /// A conversation id as the agents write them (UUIDs): ASCII letters, digits and "-",
    /// starting with a letter or digit so it can never read as an option.
    static func isSafeId(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, isAlphanumeric(first),
              (1...maxIdBytes).contains(id.utf8.count)
        else { return false }
        return id.unicodeScalars.allSatisfy { isAlphanumeric($0) || $0 == "-" }
    }

    /// A model or effort name (`opus[1m]`, `gpt-5.5`, `xhigh`): letters, digits and
    /// `. _ - : [ ]`, starting with a letter or digit.
    static func isSafeOption(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first, isAlphanumeric(first),
              (1...maxOptionBytes).contains(value.utf8.count)
        else { return false }
        return value.unicodeScalars.allSatisfy { isAlphanumeric($0) || ".-_:[]".unicodeScalars.contains($0) }
    }

    /// At most `maxExtraArguments`, each non-empty, bounded and free of control characters.
    static func areSafeArguments(_ arguments: [String]) -> Bool {
        arguments.count <= maxExtraArguments && arguments.allSatisfy { argument in
            (1...maxArgumentBytes).contains(argument.utf8.count)
                && !argument.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
    }
}

/// The launch records, in the session's own row of `sessions`: the same columns as the
/// lifecycle's `SessionLaunch`, seen with what a resume needs. The agent is the session's
/// own (`sessions.agent`), never stored twice. Extra arguments are not stored: nothing
/// passes any to a driven session.
extension Store {
    /// Replaces what a resume of `record.sessionId` repeats; the version the session was
    /// launched on is the lifecycle's and stays. Nothing is stored for a session that does
    /// not exist.
    public func saveLaunch(_ record: LaunchRecord) throws {
        try queue.sync {
            try database.execute(
                """
                UPDATE sessions SET conversation_id = ?, launch_model = ?, effort = ?, working_directory = ?
                WHERE id = ?
                """,
                [
                    Self.optional(record.conversationId), Self.optional(record.model), Self.optional(record.effort),
                    .text(record.workingDirectory), .text(record.sessionId),
                ]
            )
        }
    }

    /// The record of `sessionId`, or nil for an unknown session. A session whose folder was
    /// never recorded ran in its project.
    public func launchRecord(sessionId: String) throws -> LaunchRecord? {
        try queue.sync {
            try database.query(
                """
                SELECT id, agent, conversation_id, launch_model, effort, COALESCE(working_directory, project_path)
                FROM sessions WHERE id = ?
                """,
                [.text(sessionId)]
            ) { row in
                LaunchRecord(
                    sessionId: try row.text(0), agent: AgentKind(rawValue: try row.text(1)) ?? .unknown,
                    conversationId: try row.optionalText(2), model: try row.optionalText(3),
                    effort: try row.optionalText(4), workingDirectory: try row.text(5)
                )
            }.first
        }
    }
}
