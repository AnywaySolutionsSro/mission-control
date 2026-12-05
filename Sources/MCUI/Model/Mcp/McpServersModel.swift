import Foundation
import MCProtocol
import Observation

/// The MCP servers sheet's subject: one agent, for a project or (nil) the user's own servers.
public struct McpSheet: Identifiable, Equatable, Sendable {
    public var agent: AgentKind
    public let projectPath: String?

    public var id: String { agent.rawValue + "|" + (projectPath ?? "") }
}

/// The MCP servers sheet's state: the lists the host sent, the open form, and the change
/// waiting for the user's Run.
///
/// Nothing here changes a server on its own: Save and Remove only ask the host for a
/// preview; only `confirm()` (the confirmation's Run) sends its token, signed from a laptop.
@MainActor
@Observable
public final class McpServersModel {
    public enum Phase: Equatable, Sendable {
        /// The list.
        case list
        /// The add or edit form.
        case form(McpServerDraft)
        /// The exact commands, waiting for Run.
        case confirm(McpChangePreview)
        /// Run was pressed; the result is awaited.
        case running(McpChangePreview)
    }

    public private(set) var sheet: McpSheet?
    public private(set) var phase: Phase = .list
    public private(set) var lists: [String: McpServerList] = [:]
    /// Lists asked for and not answered yet, by sheet id.
    public private(set) var loading: Set<String> = []
    /// The row the keyboard is on.
    public var selected: String?
    /// What the last change came to, or the host's refusal, for the sheet.
    public private(set) var notice: McpNotice?
    /// The server the open edit started from: the confirmation shows it beside the change.
    public private(set) var editing: McpServerEntry?

    @ObservationIgnored var send: (ClientMessage) -> Void = { _ in }
    /// Sends the confirmation with a proof of `statement` (from a laptop, after Touch ID);
    /// `declined` runs when the person declined.
    @ObservationIgnored var sendProven: (PresenceStatement, String, @escaping @MainActor () -> Void, @escaping @MainActor (PresenceProof?) -> ClientMessage) -> Void = {
        _, _, _, make in
    }

    public init() {}

    static let proofReason = "change an MCP server on the Studio"

    // MARK: The sheet

    public func open(_ sheet: McpSheet) {
        self.sheet = sheet
        phase = .list
        notice = nil
        selected = nil
        refresh()
    }

    /// Closes the sheet; a confirmation still open is discarded on the host.
    public func close() {
        if case .confirm(let preview) = phase { send(.discardMcpChange(token: preview.token)) }
        sheet = nil
        phase = .list
        notice = nil
    }

    /// Shows the other agent's servers for the same project.
    public func show(agent: AgentKind) {
        guard var sheet, sheet.agent != agent, case .list = phase else { return }
        sheet.agent = agent
        open(sheet)
    }

    public func refresh() {
        guard let sheet else { return }
        loading.insert(sheet.id)
        send(.listMcpServers(agent: sheet.agent, projectPath: sheet.projectPath))
    }

    /// The open sheet's list, if the host sent one.
    public var list: McpServerList? {
        sheet.flatMap { lists[$0.id] }
    }

    public var isLoading: Bool {
        sheet.map { loading.contains($0.id) } ?? false
    }

    /// The row the keyboard is on, or the first.
    public var selectedServer: McpServerEntry? {
        let servers = list?.servers ?? []
        return servers.first { $0.id == selected } ?? servers.first
    }

    public func move(by step: Int) {
        let servers = list?.servers ?? []
        guard !servers.isEmpty else { return }
        // No row chosen yet, or one the list no longer has: from the first.
        let index = servers.firstIndex { $0.id == selected } ?? 0
        selected = servers[min(max(index + step, 0), servers.count - 1)].id
    }

    // MARK: Form

    public func beginAdd() {
        guard let sheet, case .list = phase else { return }
        notice = nil
        editing = nil
        phase = .form(McpServerDraft(agent: sheet.agent, projectScoped: sheet.projectPath != nil))
    }

    /// Only a server Octopod can write back as it is (`McpServerEntry.canEdit`).
    public func beginEdit(_ server: McpServerEntry) {
        guard let sheet, case .list = phase, server.canEdit else { return }
        notice = nil
        editing = server
        phase = .form(McpServerDraft(agent: sheet.agent, editing: server, projectScoped: sheet.projectPath != nil))
    }

    /// "They are right" on arguments read back from text.
    public func confirmArgs() {
        guard case .form(var draft) = phase else { return }
        draft.confirmArgs()
        phase = .form(draft)
    }

    /// The form's fields as the user changes them.
    public func update(_ draft: McpServerDraft) {
        guard case .form = phase else { return }
        phase = .form(draft)
    }

    /// Back, or close. A confirmation that is left is discarded on the host too, with the
    /// secrets its preview holds. Leaving a change that is running discards its token too, so
    /// a Run still waiting for Touch ID is refused; one already sent may have been made.
    public func cancel() {
        switch phase {
        case .list: close()
        case .form: phase = .list
        case .confirm(let preview):
            send(.discardMcpChange(token: preview.token))
            phase = .list
        case .running(let preview):
            send(.discardMcpChange(token: preview.token))
            leaveUnanswered()
        }
    }

    static let unansweredNotice = "The Studio didn’t answer. The change may or may not have been made: press Refresh to read the list again."

    /// The link to the Studio dropped: nothing more is coming for this sheet. A list still
    /// loading stops, and a change that is running goes back to the list unanswered.
    func linkLost() {
        loading.removeAll()
        if case .running = phase { leaveUnanswered() }
    }

    /// A change whose result will not come: back to the list, saying it may have been made.
    private func leaveUnanswered() {
        phase = .list
        notice = McpNotice(succeeded: false, text: Self.unansweredNotice)
    }

    /// Save: the form's change, when it is valid, goes to the host for a preview.
    public func submit() {
        guard let sheet, case .form(let draft) = phase else { return }
        guard let change = draft.change else { return }
        send(.previewMcpChange(agent: sheet.agent, projectPath: sheet.projectPath, change: change))
    }

    public func remove(_ server: McpServerEntry) {
        guard let sheet, case .list = phase, server.isEditable else { return }
        notice = nil
        editing = nil
        send(.previewMcpChange(agent: sheet.agent, projectPath: sheet.projectPath, change: .remove(name: server.name, scope: server.scope)))
    }

    // MARK: Confirmation

    /// Run: the preview's token goes back, signed from a laptop. A declined prompt sends
    /// nothing and keeps the confirmation open.
    public func confirm() {
        guard case .confirm(let preview) = phase else { return }
        phase = .running(preview)
        sendProven(PresenceStatement.mcpChange(preview), Self.proofReason, { [weak self] in
            guard let self, case .running(let running) = self.phase, running.token == preview.token else { return }
            self.phase = .confirm(preview)
        }) { proof in
            .confirmMcpChange(token: preview.token, proof: proof)
        }
    }

    // MARK: Replies

    func apply(_ message: ServerMessage) {
        switch message {
        case .mcpServers(let list):
            let key = McpSheet(agent: list.agent, projectPath: list.projectPath).id
            lists[key] = McpServerList(
                agent: list.agent, projectPath: list.projectPath, servers: Array(list.servers.prefix(Self.maxServers)), failure: list.failure)
            loading.remove(key)
        case .mcpChangePreview(let preview):
            guard let sheet, preview.agent == sheet.agent, preview.projectPath == sheet.projectPath else { return }
            switch phase {
            case .list, .form: phase = .confirm(preview)
            case .confirm, .running: return
            }
        case .mcpChangeResult(let result):
            guard case .running(let preview) = phase, preview.agent == result.agent, preview.projectPath == result.projectPath else { return }
            phase = .list
            notice = McpNotice(succeeded: result.succeeded, text: result.message)
        default:
            return
        }
    }

    /// The host refused a request of this sheet: the list stops loading, a confirmation
    /// still running goes back to the list, and the sheet says why.
    func failed(_ request: String, _ message: String) {
        guard let sheet else { return }
        switch request {
        case RequestName.listMcpServers:
            loading.remove(sheet.id)
        case RequestName.confirmMcpChange:
            if case .running = phase { phase = .list }
        default:
            break
        }
        notice = McpNotice(succeeded: false, text: message)
    }

    static let maxServers = 128
}

/// One line the sheet shows about the last change or refusal, cleaned for display.
public struct McpNotice: Equatable, Sendable {
    public let succeeded: Bool
    public let text: String

    init(succeeded: Bool, text: String) {
        self.succeeded = succeeded
        self.text = TextSanitizer.plain(text, maxLength: 400)
    }
}
