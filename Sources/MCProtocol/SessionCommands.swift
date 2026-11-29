import Foundation

/// Something the host does to a session's agent through its protocol, for the palette's
/// native rows (`ClientMessage.runCommand`). The host validates every argument; an agent
/// that cannot do one answers with an error.
public enum SessionCommand: Codable, Sendable, Hashable {
    /// A command without its arguments: what a catalog row runs and what an output answers.
    public enum Name: String, Codable, Sendable, CaseIterable {
        case compact, newConversation, review, rewindFiles, rewindConversation, fork, mcpList, mcpReconnect, mcpToggle, mcpLogin
        case context, usage, status, permissionRules, hooks, memoryFiles, stopTask, taskOutput, reloadPlugins, reloadSkills
        case addDirectory, export, goal, memoryMode, queueList, queueDelete, cleanBackground
    }

    case compact(instructions: String?), newConversation, review(ReviewTarget), rewindFiles(itemId: String, dryRun: Bool)
    case rewindConversation(itemId: String), fork(itemId: String?), mcpList, mcpReconnect(server: String)
    case mcpToggle(server: String, enabled: Bool), mcpLogin(server: String), context, usage, status, permissionRules, hooks
    case memoryFiles, stopTask(id: String), taskOutput(id: String), reloadPlugins, reloadSkills, addDirectory(path: String)
    case export, goal(String?), memoryMode(Bool), queueList, queueDelete(id: String), cleanBackground

    public var name: Name {
        switch self {
        case .compact: .compact
        case .newConversation: .newConversation
        case .review: .review
        case .rewindFiles: .rewindFiles
        case .rewindConversation: .rewindConversation
        case .fork: .fork
        case .mcpList: .mcpList
        case .mcpReconnect: .mcpReconnect
        case .mcpToggle: .mcpToggle
        case .mcpLogin: .mcpLogin
        case .context: .context
        case .usage: .usage
        case .status: .status
        case .permissionRules: .permissionRules
        case .hooks: .hooks
        case .memoryFiles: .memoryFiles
        case .stopTask: .stopTask
        case .taskOutput: .taskOutput
        case .reloadPlugins: .reloadPlugins
        case .reloadSkills: .reloadSkills
        case .addDirectory: .addDirectory
        case .export: .export
        case .goal: .goal
        case .memoryMode: .memoryMode
        case .queueList: .queueList
        case .queueDelete: .queueDelete
        case .cleanBackground: .cleanBackground
        }
    }

    /// One command of every name, in the order of `Name.allCases`: for tests that must cover
    /// them all (a driver answers each one, or says it cannot).
    public static let allSamples: [SessionCommand] = [
        .compact(instructions: "keep the decisions"), .newConversation, .review(.uncommitted),
        .rewindFiles(itemId: "item-1", dryRun: true), .rewindConversation(itemId: "item-1"), .fork(itemId: nil),
        .mcpList, .mcpReconnect(server: "github"), .mcpToggle(server: "github", enabled: false), .mcpLogin(server: "github"),
        .context, .usage, .status, .permissionRules, .hooks, .memoryFiles, .stopTask(id: "task-1"),
        .taskOutput(id: "task-1"), .reloadPlugins, .reloadSkills, .addDirectory(path: "/tmp/extra"), .export,
        .goal("ship it"), .memoryMode(true), .queueList, .queueDelete(id: "queued-1"), .cleanBackground,
    ]
}

/// What a review looks at.
public enum ReviewTarget: Codable, Sendable, Hashable {
    case uncommitted, baseBranch(String), commit(String), custom(String)
}

/// The answer to a `SessionCommand` (`ServerMessage.commandOutput`). Its text is the agent's:
/// bounded and cleaned by the host, drawn as untrusted.
public enum CommandOutput: Sendable, Hashable {
    case done, text(String), table(title: String, rows: [[String]]), mcp([McpServerInfo])
    case rewindPreview(files: [String], added: Int, removed: Int), openURL(String), forked(conversationId: String)
    /// An output from a newer host; the client only says the command ran.
    case unknown
}

/// The same shape Swift synthesises (`{"<case>":{<labels or _0>}}`), written by hand so a
/// newer host's output decodes as `.unknown` instead of ending the connection.
extension CommandOutput: Codable {
    private enum Case: String, CodingKey {
        case done, text, table, mcp, rewindPreview, openURL, forked, unknown
    }

    private enum Fields: String, CodingKey {
        case title, rows, files, added, removed, conversationId
        case value = "_0"
    }

    public init(from decoder: any Decoder) throws {
        // Every key, known or not: a keyed container would hide the unknown ones.
        let keys = try decoder.singleValueContainer().decode([String: JSONValue].self).keys
        guard keys.count == 1, let kind = keys.first.flatMap(Case.init(rawValue:)) else {
            self = .unknown
            return
        }
        let fields = try decoder.container(keyedBy: Case.self).nestedContainer(keyedBy: Fields.self, forKey: kind)
        switch kind {
        case .done: self = .done
        case .text: self = .text(try fields.decode(String.self, forKey: .value))
        case .table:
            self = .table(
                title: try fields.decode(String.self, forKey: .title), rows: try fields.decode([[String]].self, forKey: .rows))
        case .mcp: self = .mcp(try fields.decode([McpServerInfo].self, forKey: .value))
        case .rewindPreview:
            self = .rewindPreview(
                files: try fields.decode([String].self, forKey: .files), added: try fields.decode(Int.self, forKey: .added),
                removed: try fields.decode(Int.self, forKey: .removed))
        case .openURL: self = .openURL(try fields.decode(String.self, forKey: .value))
        case .forked: self = .forked(conversationId: try fields.decode(String.self, forKey: .conversationId))
        case .unknown: self = .unknown
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Case.self)
        switch self {
        case .done:
            _ = container.nestedContainer(keyedBy: Fields.self, forKey: .done)
        case .text(let text):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .text)
            try fields.encode(text, forKey: .value)
        case .table(let title, let rows):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .table)
            try fields.encode(title, forKey: .title)
            try fields.encode(rows, forKey: .rows)
        case .mcp(let servers):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .mcp)
            try fields.encode(servers, forKey: .value)
        case .rewindPreview(let files, let added, let removed):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .rewindPreview)
            try fields.encode(files, forKey: .files)
            try fields.encode(added, forKey: .added)
            try fields.encode(removed, forKey: .removed)
        case .openURL(let url):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .openURL)
            try fields.encode(url, forKey: .value)
        case .forked(let conversationId):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .forked)
            try fields.encode(conversationId, forKey: .conversationId)
        case .unknown:
            _ = container.nestedContainer(keyedBy: Fields.self, forKey: .unknown)
        }
    }
}
