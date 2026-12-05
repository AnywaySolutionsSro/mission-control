import Foundation

/// A session the user started from a supervisor proposal (a thread message's "Proposed
/// session" card, or an idea card), as the host recorded it. A proposal that has one is
/// never startable again: its card shows the session (while it exists) or that it ended.
/// Sent in `ThreadMessage.started` and `SupervisorIdea.started`; absent from older hosts.
public struct ProposalStart: Codable, Sendable, Hashable {
    /// The session it started (it may have ended since); empty for a dismissed proposal.
    public let sessionId: String
    public let at: Date
    /// The user dismissed the proposal instead (W4-ROOTS fix wave): it never starts. Absent
    /// from older hosts; an older client reads a dismissed proposal as one whose session ended.
    public let dismissed: Bool?

    public init(sessionId: String, at: Date, dismissed: Bool? = nil) {
        self.sessionId = sessionId
        self.at = at
        self.dismissed = dismissed
    }

    /// The record of a dismissal at `at`.
    public static func dismissal(at: Date) -> ProposalStart {
        ProposalStart(sessionId: "", at: at, dismissed: true)
    }
}

/// Where a session the user starts comes from, when it is a supervisor proposal
/// (`ClientMessage.startSession`'s `origin`). The host records the start against it and
/// refuses a second start of the same proposal; a host that predates it ignores it.
public struct StartOrigin: Codable, Sendable, Hashable {
    /// The thread message whose proposal card started it.
    public let messageId: UUID?
    /// The idea it carries out: the idea card's, or the one the proposal names.
    public let ideaId: UUID?
    /// The proposal record (`SupervisorProposal`) it carries out. Absent from older clients;
    /// a host that predates it ignores it.
    public let proposalId: UUID?
    /// Which brief of the proposal it starts: its position in a batch, 0 (or absent) for a
    /// single brief. Absent from older clients.
    public let briefIndex: Int?
    /// The revision of the brief the user edited on the start sheet (`reviseBrief`); absent
    /// for the brief as proposed.
    public let revision: Int?
    /// The ticked rows of a batch, in the order one presence proof signed them
    /// (`PresenceStatement.startBriefs`); absent for a start proven on its own.
    public let batch: [Int]?

    public init(
        messageId: UUID?, ideaId: UUID?, proposalId: UUID? = nil, briefIndex: Int? = nil, revision: Int? = nil, batch: [Int]? = nil
    ) {
        self.messageId = messageId
        self.ideaId = ideaId
        self.proposalId = proposalId
        self.briefIndex = briefIndex
        self.revision = revision
        self.batch = batch
    }

    /// The origin of a session started from a proposal record, for its brief at `brief`.
    public init(proposal: UUID, brief: Int? = nil, revision: Int? = nil, batch: [Int]? = nil) {
        self.init(messageId: nil, ideaId: nil, proposalId: proposal, briefIndex: brief, revision: revision, batch: batch)
    }

    /// The same origin, started as part of the batch `rows`.
    public func with(batch rows: [Int]) -> StartOrigin {
        StartOrigin(messageId: messageId, ideaId: ideaId, proposalId: proposalId, briefIndex: briefIndex, revision: revision, batch: rows)
    }
}

extension ThreadMessage {
    /// The same message with the host's record of the session its proposal started.
    public func with(started: ProposalStart?) -> ThreadMessage {
        ThreadMessage(
            id: id, projectPath: projectPath, role: role, body: body, at: at, ideaId: ideaId, action: action,
            contextLabel: contextLabel, started: started)
    }

    /// The idea a session proposal of this message carries out, if any.
    public var proposedIdeaId: UUID? {
        guard case .startSession(let ideaId, _)? = action else { return nil }
        return ideaId
    }
}

extension SupervisorIdea {
    /// The same idea with the host's record of the session it started.
    public func with(started: ProposalStart?) -> SupervisorIdea {
        SupervisorIdea(
            id: id, projectPath: projectPath, kind: kind, title: title, rationale: rationale,
            proposedPrompt: proposedPrompt, businessLogic: businessLogic, status: status, createdAt: createdAt,
            started: started)
    }
}
