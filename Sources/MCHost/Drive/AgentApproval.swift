import Foundation
import MCProtocol

/// The agent's own id for a request it waits on. Only an id the live process sent is answered.
public struct AgentRequestID: Hashable, Sendable {
    public let raw: String

    public init(raw: String) {
        self.raw = raw
    }
}

/// Something the agent asks before it goes on. Every string and JSON value is the agent's:
/// untrusted, and bounded before it is stored or shown.
public struct ApprovalRequest: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case tool(name: String, input: JSONValue)
        /// `nil` when the question could not be read: it is then shown as deny-only.
        case question(QuestionPrompt?, raw: JSONValue)
        case plan(text: String, raw: JSONValue)
        case elicitation(server: String, message: String, form: FormPrompt?, url: String?)
    }

    public let id: AgentRequestID
    public let kind: Kind
    public let toolUseId: String?
    /// Where the request runs, if the agent says: the phone approves only inside the checkout.
    public let cwd: String?
    /// The agent offered an allow for the rest of the session.
    public let offersSessionScope: Bool
    /// Never the rules' to allow (Codex's request for more permissions).
    public let alwaysEscalate: Bool
    /// False when the request could not be decoded or shown in full: it can only be denied.
    public let readable: Bool
    /// What an allow "for this session" adds, in the words the card shows: the rules the
    /// agent would then apply by itself. `nil` when the session is not offered, and when
    /// what it would add cannot be said exactly: then it is not offered either.
    public let sessionRule: String?
    /// What tells this request from any other the agent sends under the same id: the driver
    /// answers only the open request that carries it. `nil` from a driver that has none.
    public let digest: String?

    public init(
        id: AgentRequestID, kind: Kind, toolUseId: String?, cwd: String?, offersSessionScope: Bool,
        alwaysEscalate: Bool, readable: Bool, sessionRule: String? = nil, digest: String? = nil
    ) {
        self.sessionRule = sessionRule
        self.digest = digest
        self.id = id
        self.kind = kind
        self.toolUseId = toolUseId
        self.cwd = cwd
        self.offersSessionScope = offersSessionScope
        self.alwaysEscalate = alwaysEscalate
        self.readable = readable
    }
}

extension ApprovalRequest {
    /// The same request, told apart by `digest`.
    func with(digest: String) -> ApprovalRequest {
        ApprovalRequest(
            id: id, kind: kind, toolUseId: toolUseId, cwd: cwd, offersSessionScope: offersSessionScope,
            alwaysEscalate: alwaysEscalate, readable: readable, sessionRule: sessionRule, digest: digest)
    }
}

/// The answer to an `ApprovalRequest`. An allow is only ever a rule's or the user's.
public enum ApprovalAnswer: Sendable, Equatable {
    case allow(scope: DecisionScope, switchMode: PermissionMode?)
    case deny(message: String?)
    case answers([QuestionAnswer]), skipQuestion
    case form(accepted: Bool, values: [String: JSONValue])
}
