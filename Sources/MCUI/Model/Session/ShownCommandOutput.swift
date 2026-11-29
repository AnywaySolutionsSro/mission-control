import Foundation
import MCProtocol

/// A command's answer (`ServerMessage.commandOutput`) as `CommandOutputView` draws it: the
/// host's text is the agent's, so every string is sanitized and every list cut here, once,
/// when it arrives. A link is shown as text and opened only when the user asks, and only an
/// `http` or `https` one.
public struct ShownCommandOutput: Equatable, Identifiable, Sendable {
    public enum Content: Equatable, Sendable {
        /// The command ran; nothing more to show.
        case done(String)
        case text(String)
        case table(title: String, rows: [[String]], hidden: Int)
        case mcp([McpRow])
        case rewindPreview(files: [String], hidden: Int, added: Int, removed: Int)
        /// The link as shown; `url` only when it may be opened.
        case link(text: String, url: URL?)
    }

    public struct McpRow: Equatable, Sendable {
        public let name: String
        public let state: String
        public let tools: Int?
    }

    public enum Limits {
        public static let text = 16_000
        public static let rows = 200
        public static let columns = 8
        public static let cell = 200
        public static let title = 120
        public static let servers = 128
        public static let files = 200
        public static let path = 240
        public static let url = 2_048
    }

    /// Given by the model, one per answer: a new answer is a new card.
    public let id: Int
    public let command: SessionCommand.Name
    public let title: String
    public let content: Content
    /// The item of the dry run this preview answers (set only on a rewind preview that
    /// came while this client's dry run was the last one sent).
    public let rewindItem: String?

    public init(id: Int = 0, command: SessionCommand.Name, output: CommandOutput, rewindItem: String? = nil) {
        self.id = id
        self.command = command
        if command == .rewindFiles, case .rewindPreview = output {
            self.rewindItem = rewindItem
        } else {
            self.rewindItem = nil
        }
        title = Self.title(for: command)
        content = Self.content(of: output)
    }

    static func content(of output: CommandOutput) -> Content {
        switch output {
        case .done: .done("Done.")
        case .unknown: .done("The command ran.")
        case .forked: .done("Forked into a new conversation.")
        case .text(let text): .text(lines(text))
        case .table(let title, let rows): table(title: title, rows: rows)
        case .mcp(let servers): .mcp(servers.prefix(Limits.servers).map(mcpRow))
        case .rewindPreview(let files, let added, let removed):
            .rewindPreview(
                files: files.prefix(Limits.files).map { CardText.plain($0, maxLength: Limits.path) },
                hidden: max(files.count - Limits.files, 0), added: max(added, 0), removed: max(removed, 0))
        case .openURL(let link): self.link(link)
        }
    }

    static func table(title: String, rows: [[String]]) -> Content {
        let shown = rows.prefix(Limits.rows).map { row in
            row.prefix(Limits.columns).map { CardText.plain($0, maxLength: Limits.cell) }
        }
        return .table(
            title: CardText.plain(title, maxLength: Limits.title), rows: Array(shown),
            hidden: max(rows.count - Limits.rows, 0))
    }

    static func mcpRow(_ server: McpServerInfo) -> McpRow {
        McpRow(
            name: CardText.plain(server.name, maxLength: SessionCatalogStore.Text.name), state: label(of: server.state),
            tools: server.toolCount.map { max($0, 0) })
    }

    static func label(of state: McpServerInfo.State) -> String {
        switch state {
        case .connected: "Connected"
        case .pending: "Connecting"
        case .failed: "Failed"
        case .needsAuth: "Needs sign-in"
        case .disabled: "Off"
        case .unknown: "Unknown"
        }
    }

    /// The link as plain text; openable only when it is one `http(s)` URL with a host and
    /// no user name or password (`https://bank.example@evil.example` reads as the first).
    static func link(_ text: String) -> Content {
        let shown = CardText.plain(text, maxLength: Limits.url)
        let isClean = shown == text && text.utf8.count <= Limits.url && !text.contains(where: \.isWhitespace)
        let url = URL(string: text).flatMap { url -> URL? in
            guard isClean, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
            return url
        }
        return .link(text: shown, url: url)
    }

    /// Each line sanitized on its own, line breaks kept, at most `Limits.text` in all.
    static func lines(_ text: String) -> String {
        var budget = Limits.text
        var lines: [String] = []
        for line in TimelineText.bounded(text, Limits.text).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            guard budget > 0 else { break }
            let clean = CardText.plain(String(line), maxLength: budget)
            lines.append(clean)
            budget -= clean.count + 1
        }
        return lines.joined(separator: "\n")
    }

    static func title(for command: SessionCommand.Name) -> String {
        switch command {
        case .context: "Context"
        case .usage: "Usage and limits"
        case .status, .memoryMode: "Session info"
        case .mcpList, .mcpReconnect, .mcpToggle, .mcpLogin: "MCP servers"
        case .permissionRules: "Permission rules"
        case .hooks: "Hooks"
        case .memoryFiles: "Memory files"
        case .rewindFiles: "Rewind files"
        case .export: "Export"
        case .review: "Review"
        default: "Command"
        }
    }
}
