import Foundation

/// Something the host does to a session's agent through its protocol, for the palette's
/// native rows (`ClientMessage.runCommand`). The host validates every argument; an agent
/// that cannot do one answers with an error.
///
/// Decoding never fails for a JSON object: a command this version does not know, or whose
/// arguments it cannot read, is `.unknown`, which the host answers with an error. So a newer
/// peer's command never ends the connection.
public enum SessionCommand: Codable, Sendable, Hashable {
    /// A command without its arguments: what a catalog row runs and what an output answers.
    public enum Name: String, Codable, Sendable, CaseIterable {
        case compact, newConversation, review, rewindFiles, rewindConversation, fork, mcpList, mcpReconnect, mcpToggle, mcpLogin
        case context, usage, status, permissionRules, hooks, memoryFiles, stopTask, taskOutput, reloadPlugins, reloadSkills
        case addDirectory, export, goal, memoryMode, queueList, queueDelete, cleanBackground
        /// A name from a newer peer. Not a command: it is not in `allCases`.
        case unknown

        /// Every command this version knows. `unknown` is left out.
        public static let allCases: [Name] = [
            .compact, .newConversation, .review, .rewindFiles, .rewindConversation, .fork, .mcpList, .mcpReconnect,
            .mcpToggle, .mcpLogin, .context, .usage, .status, .permissionRules, .hooks, .memoryFiles, .stopTask,
            .taskOutput, .reloadPlugins, .reloadSkills, .addDirectory, .export, .goal, .memoryMode, .queueList,
            .queueDelete, .cleanBackground,
        ]

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    case compact(instructions: String?), newConversation, review(ReviewTarget), rewindFiles(itemId: String, dryRun: Bool)
    case rewindConversation(itemId: String), fork(itemId: String?), mcpList, mcpReconnect(server: String)
    case mcpToggle(server: String, enabled: Bool), mcpLogin(server: String), context, usage, status, permissionRules, hooks
    case memoryFiles, stopTask(id: String), taskOutput(id: String), reloadPlugins, reloadSkills, addDirectory(path: String)
    case export, goal(String?), memoryMode(Bool), queueList, queueDelete(id: String), cleanBackground
    /// A command from a newer peer, or one whose arguments did not decode. Never run.
    case unknown

    /// True when this version cannot run it: an unknown command, or a known one with an
    /// argument it cannot read. The host answers these with an error.
    public var isUnknown: Bool {
        self == .unknown || self == .review(.unknown)
    }

    /// True when a laptop must prove presence to run it: it changes what the agent may do,
    /// which files it holds, what it loads or what the user's configuration says, or it
    /// starts something outside this conversation. The host decides with each driver's own
    /// table (`ClaudeParity`, `CodexParity`), which agree with this one; the client signs
    /// the request when this says so. A dry run of a rewind changes nothing.
    public var needsPresence: Bool {
        switch self {
        case .rewindFiles(_, let dryRun): !dryRun
        case .rewindConversation, .fork, .mcpReconnect, .mcpToggle, .mcpLogin, .reloadPlugins, .reloadSkills, .addDirectory,
             .memoryMode:
            true
        case .compact, .newConversation, .review, .mcpList, .context, .usage, .status, .permissionRules, .hooks, .memoryFiles,
             .stopTask, .taskOutput, .export, .goal, .queueList, .queueDelete, .cleanBackground:
            false
        // Never run; if it ever were, not without the user.
        case .unknown: true
        }
    }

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
        case .unknown: .unknown
        }
    }

    /// The same shape Swift synthesises for `encode` (`{"<case>":{<labels or _0>}}`), read by
    /// hand so that anything unreadable inside the object is `.unknown`. Only a value that is
    /// not an object is refused.
    public init(from decoder: any Decoder) throws {
        guard let name = try WireCase.name(in: decoder).flatMap(Name.init(rawValue:)) else {
            self = .unknown
            return
        }
        self = (try? Self.decode(name, from: decoder)) ?? .unknown
    }

    private static func decode(_ name: Name, from decoder: any Decoder) throws -> SessionCommand {
        let fields = try WireCase.fields(of: name.rawValue, in: decoder)
        switch name {
        case .compact: return .compact(instructions: try fields.decodeIfPresent(String.self, forKey: "instructions"))
        case .newConversation: return .newConversation
        case .review: return .review(try fields.decode(ReviewTarget.self, forKey: WireKey.value))
        case .rewindFiles:
            return .rewindFiles(itemId: try fields.decode(String.self, forKey: "itemId"), dryRun: try fields.decode(Bool.self, forKey: "dryRun"))
        case .rewindConversation: return .rewindConversation(itemId: try fields.decode(String.self, forKey: "itemId"))
        case .fork: return .fork(itemId: try fields.decodeIfPresent(String.self, forKey: "itemId"))
        case .mcpList: return .mcpList
        case .mcpReconnect: return .mcpReconnect(server: try fields.decode(String.self, forKey: "server"))
        case .mcpToggle:
            return .mcpToggle(server: try fields.decode(String.self, forKey: "server"), enabled: try fields.decode(Bool.self, forKey: "enabled"))
        case .mcpLogin: return .mcpLogin(server: try fields.decode(String.self, forKey: "server"))
        case .context: return .context
        case .usage: return .usage
        case .status: return .status
        case .permissionRules: return .permissionRules
        case .hooks: return .hooks
        case .memoryFiles: return .memoryFiles
        case .stopTask: return .stopTask(id: try fields.decode(String.self, forKey: "id"))
        case .taskOutput: return .taskOutput(id: try fields.decode(String.self, forKey: "id"))
        case .reloadPlugins: return .reloadPlugins
        case .reloadSkills: return .reloadSkills
        case .addDirectory: return .addDirectory(path: try fields.decode(String.self, forKey: "path"))
        case .export: return .export
        case .goal: return .goal(try fields.decodeIfPresent(String.self, forKey: WireKey.value))
        case .memoryMode: return .memoryMode(try fields.decode(Bool.self, forKey: WireKey.value))
        case .queueList: return .queueList
        case .queueDelete: return .queueDelete(id: try fields.decode(String.self, forKey: "id"))
        case .cleanBackground: return .cleanBackground
        case .unknown: return .unknown
        }
    }

    /// One command of every name, in the order of `Name.allCases` (so without `.unknown`):
    /// for tests that must cover them all (a driver answers each one, or says it cannot).
    public static let allSamples: [SessionCommand] = [
        .compact(instructions: "keep the decisions"), .newConversation, .review(.uncommitted),
        .rewindFiles(itemId: "item-1", dryRun: true), .rewindConversation(itemId: "item-1"), .fork(itemId: nil),
        .mcpList, .mcpReconnect(server: "github"), .mcpToggle(server: "github", enabled: false), .mcpLogin(server: "github"),
        .context, .usage, .status, .permissionRules, .hooks, .memoryFiles, .stopTask(id: "task-1"),
        .taskOutput(id: "task-1"), .reloadPlugins, .reloadSkills, .addDirectory(path: "/tmp/extra"), .export,
        .goal("ship it"), .memoryMode(true), .queueList, .queueDelete(id: "queued-1"), .cleanBackground,
    ]
}

/// What a review looks at. A target this version cannot read decodes as `.unknown`.
public enum ReviewTarget: Codable, Sendable, Hashable {
    case uncommitted, baseBranch(String), commit(String), custom(String)
    /// A target from a newer peer; a review of it is refused.
    case unknown

    /// The synthesized shape, read by hand: only a value that is not an object is refused.
    public init(from decoder: any Decoder) throws {
        guard let name = try WireCase.name(in: decoder) else {
            self = .unknown
            return
        }
        let value = try? WireCase.fields(of: name, in: decoder).decode(String.self, forKey: WireKey.value)
        switch (name, value) {
        case ("uncommitted", _): self = .uncommitted
        case ("baseBranch", let branch?): self = .baseBranch(branch)
        case ("commit", let commit?): self = .commit(commit)
        case ("custom", let text?): self = .custom(text)
        default: self = .unknown
        }
    }
}

/// A key of a hand-read enum object: a case name, a label, or `_0` for an unlabelled value.
struct WireKey: CodingKey, ExpressibleByStringLiteral {
    static let value: WireKey = "_0"

    let stringValue: String
    var intValue: Int? { nil }

    init(stringLiteral value: String) {
        stringValue = value
    }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}

/// Reads an enum in the shape Swift synthesises, `{"<case>":{<labels or _0>}}`, without
/// failing on a case it does not know.
enum WireCase {
    /// The case name: the object's one key. Nil when the object has no key or several.
    /// Throws when the value is not an object.
    static func name(in decoder: any Decoder) throws -> String? {
        // Every key, known or not: a keyed container would hide the unknown ones.
        let keys = try decoder.singleValueContainer().decode([String: JSONValue].self).keys
        return keys.count == 1 ? keys.first : nil
    }

    /// The fields of case `name`.
    static func fields(of name: String, in decoder: any Decoder) throws -> KeyedDecodingContainer<WireKey> {
        try decoder.container(keyedBy: WireKey.self).nestedContainer(keyedBy: WireKey.self, forKey: WireKey(stringValue: name))
    }
}

/// The answer to a `SessionCommand` (`ServerMessage.commandOutput`). Its text is the agent's:
/// bounded and cleaned by the host, drawn as untrusted.
public enum CommandOutput: Sendable, Hashable {
    case done, text(String), table(title: String, rows: [[String]]), mcp([McpServerInfo])
    case rewindPreview(files: [String], added: Int, removed: Int), openURL(String), forked(conversationId: String)
    /// An MCP server's sign-in page (`mcpLogin`), and the localhost port of the Studio its
    /// agent waits on for the callback (nil: the page needs no callback here). The client
    /// forwards only that port, and only when the page's `redirect_uri` names it.
    case signInPage(url: String, callbackPort: Int?)
    /// An output from a newer host; the client only says the command ran.
    case unknown
}

/// The same shape Swift synthesises (`{"<case>":{<labels or _0>}}`), written by hand so a
/// newer host's output decodes as `.unknown` instead of ending the connection.
extension CommandOutput: Codable {
    private enum Case: String, CodingKey {
        case done, text, table, mcp, rewindPreview, openURL, forked, signInPage, unknown
    }

    private enum Fields: String, CodingKey {
        case title, rows, files, added, removed, conversationId, url, callbackPort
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
        case .signInPage:
            self = .signInPage(
                url: try fields.decode(String.self, forKey: .url), callbackPort: try fields.decodeIfPresent(Int.self, forKey: .callbackPort))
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
        case .signInPage(let url, let callbackPort):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .signInPage)
            try fields.encode(url, forKey: .url)
            try fields.encodeIfPresent(callbackPort, forKey: .callbackPort)
        case .unknown:
            _ = container.nestedContainer(keyedBy: Fields.self, forKey: .unknown)
        }
    }
}
