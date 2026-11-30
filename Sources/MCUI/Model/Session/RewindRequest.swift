import Foundation
import MCProtocol

/// "Rewind files to here" or "Rewind conversation to here", tied to one user message: what
/// it waits for, and what the conversation looked like when it was asked, so a question the
/// conversation has moved past is dropped instead of answered.
public struct RewindRequest: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The files go back; asked first as a dry run (`rewindFiles(dryRun: true)`).
        case files
        /// The agent forgets everything after the message; no dry run exists, so it asks.
        case conversation
    }

    public enum Phase: Equatable, Sendable {
        /// The dry run was sent at `since`; its preview has not arrived.
        case checking(since: Date)
        /// What the dry run said would change: the yes is open.
        case preview(Preview)
        /// The conversation rewind waits for the yes.
        case confirming
        /// No preview came: the host refused, or did not answer in time (sanitized).
        case failed(String)
    }

    /// What the dry run said would change, sanitized.
    public struct Preview: Equatable, Sendable {
        public let files: [String]
        public let added: Int
        public let removed: Int
        /// Files beyond those listed.
        public let moreFiles: Int
    }

    /// The session's state the question was asked against: when it changes, the question is stale.
    /// "Show earlier" only widens what is drawn: it changes none of these.
    public struct Baseline: Equatable, Sendable {
        let status: SessionStatus
        let lastItemId: String?
        let rowCount: Int
    }

    public let kind: Kind
    public let sessionId: String
    /// The user message it goes back to, exactly as the host named it.
    public let itemId: String
    /// The start of that message, sanitized, so the bar names it.
    public let excerpt: String
    public let phase: Phase
    let baseline: Baseline

    static let maxFiles = 50
    static let excerptLength = 60

    func with(phase: Phase, baseline: Baseline? = nil) -> RewindRequest {
        RewindRequest(
            kind: kind, sessionId: sessionId, itemId: itemId, excerpt: excerpt, phase: phase,
            baseline: baseline ?? self.baseline)
    }

    /// A dry run that has not answered yet.
    var isChecking: Bool {
        if case .checking = phase { return true }
        return false
    }

    /// The yes may be given: a preview of files, or a conversation rewind asked.
    var canConfirm: Bool {
        switch phase {
        case .preview, .confirming: true
        case .checking, .failed: false
        }
    }

    static func preview(files: [String], added: Int, removed: Int) -> Preview {
        Preview(
            files: files.prefix(maxFiles).map { CardText.plain($0, maxLength: AppModel.Limits.detail) },
            added: max(0, added), removed: max(0, removed), moreFiles: max(0, files.count - maxFiles))
    }
}

/// "Interrupt and open in a terminal?" waiting for its yes, and since when.
public struct TerminalAsk: Equatable, Sendable {
    public let sessionId: String
    public let askedAt: Date
}

/// An open or a return sent and not yet seen in the session's `drive`.
public struct HandoffFlight: Equatable, Sendable {
    public let target: SessionDrive
    public let sentAt: Date
}

/// An MCP sign-in this client asked a session for (`mcpLogin`), the page its agent opened,
/// and whether this Mac opened it in the browser.
public struct McpSignIn: Equatable, Sendable {
    public enum Page: Equatable, Sendable {
        case waiting
        case page(host: String, url: String)
        /// Codex sent something that is not a plain https page.
        case unreadable
        /// No page came: the host reported an error, or nothing came in time.
        case failed(String)
    }

    public let server: String
    public let page: Page
    /// When `mcpLogin` was sent: a page still awaited after the answer window ends.
    public let sentAt: Date
    /// The page opened in this Mac's browser (its callback forwarded first on a laptop), or
    /// why it could not be; nil before it is tried.
    public var opening: LoginOpening?
    /// The one port of the Studio this Mac may forward for the page's callback: the port
    /// Claude said it waits on, or the loopback port of Codex's page. Nil: none.
    public var forwardPort: Int?

    static let maxURLBytes = 2_048
    private static let hostScalars = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-".unicodeScalars)

    /// `raw` when it is an https URL of printable ASCII without `\` within `maxURLBytes`,
    /// with no user or password and a host of `[A-Za-z0-9.-]+`; otherwise `.unreadable`.
    static func page(from raw: String) -> Page {
        guard raw.utf8.count <= maxURLBytes,
              raw.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "\\" }),
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, let host = parts.host, !host.isEmpty,
              host.unicodeScalars.allSatisfy(hostScalars.contains)
        else { return .unreadable }
        return .page(host: host, url: raw)
    }

    /// Claude's page (`CommandOutput.signInPage`): readable only when its loopback
    /// `redirect_uri` names exactly the port Claude waits on, or, with no such port, names no
    /// loopback port at all. Anything else (a page that would send the browser to another
    /// port of the Studio, another session's perhaps) is `.unreadable` and forwards nothing.
    static func claudePage(_ raw: String, callbackPort: Int?) -> (page: Page, forward: Int?) {
        guard SignInLinks.callback(of: raw)?.port == callbackPort else { return (.unreadable, nil) }
        let page = page(from: raw)
        guard case .page = page else { return (page, nil) }
        return (page, callbackPort)
    }

    /// Codex's page (`CommandOutput.openURL`): its loopback `redirect_uri` port is the one
    /// forwarded.
    static func codexPage(_ raw: String) -> (page: Page, forward: Int?) {
        let page = page(from: raw)
        guard case .page = page else { return (page, nil) }
        return (page, SignInLinks.callback(of: raw)?.port)
    }

    func with(page: Page, forward: Int? = nil) -> McpSignIn {
        McpSignIn(server: server, page: page, sentAt: sentAt, opening: opening, forwardPort: forward)
    }

    func with(opening: LoginOpening) -> McpSignIn {
        McpSignIn(server: server, page: page, sentAt: sentAt, opening: opening, forwardPort: forwardPort)
    }
}
