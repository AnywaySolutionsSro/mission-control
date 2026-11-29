import Foundation
import MCProtocol

/// The request an agent asked a decision under. A decision's own `requestId` is its own id
/// (the agents' ids repeat across sessions and processes); this is the agent's, so a host
/// that restored a session from its broker's journal can find the stored decision of a
/// request the journal shows (spec §6a.2).
public struct DecisionRequestLink: Sendable, Equatable {
    public let decisionId: UUID
    /// `AgentRequestID.raw`: 1–128 bytes, as `PendingApprovals` held it.
    public let agentRequestId: String
    /// `ApprovalRequest.digest`, when the request had one.
    public let digest: String?

    public init(decisionId: UUID, agentRequestId: String, digest: String?) {
        self.decisionId = decisionId
        self.agentRequestId = agentRequestId
        self.digest = digest
    }
}

/// What the host keeps so that durable sessions survive it: the agent request behind each
/// decision, and the policy each session's agent last said it runs with.
extension Store {
    /// The most links read for one session: more than a session can have pending
    /// (`PendingApprovals.maxPerSession`) many times over.
    public static let maxRequestLinks = 512
    /// The longest policy kept, in bytes.
    public static let maxPolicyBytes = 4_096

    /// 20: one row per decision that was asked for an agent's request, and one per session
    /// whose agent reported its policy. Both are host-side only.
    static let durableMigration = [
        """
        CREATE TABLE IF NOT EXISTS decision_requests (
            decision_id TEXT PRIMARY KEY NOT NULL,
            session_id TEXT NOT NULL,
            agent_request_id TEXT NOT NULL,
            digest TEXT
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS decision_requests_session ON decision_requests (session_id)",
        """
        CREATE TABLE IF NOT EXISTS session_policies (
            session_id TEXT PRIMARY KEY NOT NULL,
            policy TEXT NOT NULL
        ) STRICT
        """,
    ]

    // MARK: Agent requests

    /// Remembers that `decision` of `sessionId` was asked for the agent's request `link`
    /// names. A link that is already stored for the decision is replaced.
    public func saveRequestLink(_ link: DecisionRequestLink, sessionId: String) throws {
        try queue.sync {
            try database.execute(
                """
                INSERT INTO decision_requests (decision_id, session_id, agent_request_id, digest) VALUES (?, ?, ?, ?)
                ON CONFLICT(decision_id) DO UPDATE SET agent_request_id = excluded.agent_request_id, digest = excluded.digest
                """,
                [.text(link.decisionId.uuidString), .text(sessionId), .text(link.agentRequestId), link.digest.map { .text($0) } ?? .null])
        }
    }

    /// The links of the session's decisions, newest decision first, at most `maxRequestLinks`.
    /// A row whose decision id does not read as a UUID is left out.
    public func requestLinks(sessionId: String) throws -> [DecisionRequestLink] {
        try queue.sync {
            try database.query(
                """
                SELECT r.decision_id, r.agent_request_id, r.digest FROM decision_requests r
                JOIN decisions d ON d.id = r.decision_id
                WHERE r.session_id = ? ORDER BY d.created_at DESC LIMIT ?
                """,
                [.text(sessionId), .int(Int64(Self.maxRequestLinks))]
            ) { row -> DecisionRequestLink? in
                guard let id = UUID(uuidString: try row.text(0)) else { return nil }
                return DecisionRequestLink(decisionId: id, agentRequestId: try row.text(1), digest: try row.optionalText(2))
            }.compactMap { $0 }
        }
    }

    /// Forgets the links of decisions that are gone (pruned).
    public func pruneRequestLinks() throws {
        try queue.sync {
            try database.execute("DELETE FROM decision_requests WHERE decision_id NOT IN (SELECT id FROM decisions)")
        }
    }

    // MARK: Policies

    /// The policy the session's agent last reported, as its driver encodes it; nil forgets
    /// it. A policy longer than `maxPolicyBytes` is not kept: the policy is then not known.
    public func setPolicy(_ policy: String?, sessionId: String) throws {
        try queue.sync {
            guard let policy, policy.utf8.count <= Self.maxPolicyBytes else {
                return try database.execute("DELETE FROM session_policies WHERE session_id = ?", [.text(sessionId)])
            }
            try database.execute(
                """
                INSERT INTO session_policies (session_id, policy) VALUES (?, ?)
                ON CONFLICT(session_id) DO UPDATE SET policy = excluded.policy
                """,
                [.text(sessionId), .text(policy)])
        }
    }

    /// The policy stored for the session, or nil.
    public func policy(sessionId: String) throws -> String? {
        try queue.sync {
            try database.query("SELECT policy FROM session_policies WHERE session_id = ?", [.text(sessionId)]) { try $0.text(0) }.first
        }
    }
}
