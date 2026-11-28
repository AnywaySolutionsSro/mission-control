import Foundation
import MCProtocol

/// Signals other parts of the app provide about a session (`AppModel.attentionSignals`). The
/// defaults say "no".
public struct AttentionSignals: Sendable {
    /// The agent's login expired (Claude `/login`, Codex login).
    public var loginRequired: @Sendable (SessionInfo) -> Bool
    /// A usage limit (≥ 95 %) or a rate limit stopped the session.
    public var limitReached: @Sendable (SessionInfo) -> Bool

    public init(
        loginRequired: @escaping @Sendable (SessionInfo) -> Bool = { _ in false },
        limitReached: @escaping @Sendable (SessionInfo) -> Bool = { _ in false }
    ) {
        self.loginRequired = loginRequired
        self.limitReached = limitReached
    }
}

/// Turns sessions and pending decisions into the "Needs you" queue. Pure: the same input
/// always gives the same items, in priority order.
enum AttentionDerivation {
    /// Everything the queue is made from.
    struct Input {
        var sessions: [SessionInfo]
        /// Every pending decision card, ignoring the search.
        var cards: [DecisionCardModel]
        var now: Date
        /// How long a working session may go without a change before it counts as stuck.
        var stuckAfter: TimeInterval
        var signals: AttentionSignals
    }

    static func items(_ input: Input) -> [AttentionItem] {
        let blocked = Set(input.cards.map(\.sessionId))
        let approvals = input.cards.map(approval)
        let others = input.sessions.compactMap { session in
            blocked.contains(session.id) ? nil : item(for: session, input: input)
        }
        return (approvals + others).sorted(by: order)
    }

    /// Approvals and questions first, then errors, then finished, then stuck; within a
    /// kind's rank, whatever has waited longest.
    static func order(_ a: AttentionItem, _ b: AttentionItem) -> Bool {
        if a.kind.priority != b.kind.priority { return a.kind.priority < b.kind.priority }
        if a.since != b.since { return a.since < b.since }
        return a.id < b.id
    }

    /// The one kind a session without a pending decision stands for, if any. The first
    /// matching rule wins.
    static func kind(of session: SessionInfo, now: Date, stuckAfter: TimeInterval, signals: AttentionSignals) -> AttentionKind? {
        if signals.loginRequired(session) { return .loginRequired }
        if signals.limitReached(session) { return .limitReached }
        // A trust question is answered by the user alone: on its card, or in the terminal.
        if session.needsTerminal == true || session.trustPrompt != nil { return .needsTerminal }
        switch session.status {
        case .errored: return .errored
        case .waitingOnMe: return .question
        // Work still running in the background: the agent continues by itself.
        case .idle where !(session.backgroundTasks ?? []).isEmpty: return nil
        case .idle, .done: return .finished
        case .working: return now.timeIntervalSince(session.lastActivity) >= stuckAfter ? .stuck : nil
        // An interrupted session is offered for resume by the recovery banner.
        case .unknown, .interrupted: return nil
        }
    }

    private static func item(for session: SessionInfo, input: Input) -> AttentionItem? {
        guard let kind = kind(of: session, now: input.now, stuckAfter: input.stuckAfter, signals: input.signals)
        else { return nil }
        let name = CardText.plain(session.displayName, maxLength: AppModel.Limits.name)
        let project = CardText.projectName(session.projectPath)
        let trust = TrustQuestion(session)
        let reason = trust.map { Self.reason($0, session: session) } ?? reason(kind, session: session, stuckAfter: input.stuckAfter)
        let raisedAt = kind == .stuck ? session.lastActivity.addingTimeInterval(input.stuckAfter) : session.lastActivity
        return AttentionItem(
            id: "\(kind.rawValue):\(session.id):\(Int64(session.lastActivity.timeIntervalSince1970 * 1000))",
            kind: kind, sessionId: session.id, sessionName: name, projectName: project,
            since: session.lastActivity, raisedAt: raisedAt, reason: reason, decisionId: nil, isSeen: false,
            searchKey: [name, project, reason, trust?.title ?? kind.title].joined(separator: " ").lowercased(),
            trust: trust
        )
    }

    private static func approval(_ card: DecisionCardModel) -> AttentionItem {
        AttentionItem(
            id: "approval:" + card.id.uuidString, kind: .approval, sessionId: card.sessionId,
            sessionName: card.sessionName, projectName: card.projectName,
            since: card.createdAt, raisedAt: card.createdAt, reason: card.headline, decisionId: card.id,
            isSeen: false, searchKey: card.searchKey
        )
    }

    /// What trusting means and which folder it is about, so the card says all the user
    /// needs to decide. The path is the host's, sanitized.
    static func reason(_ trust: TrustQuestion, session: SessionInfo) -> String {
        let line = switch (trust.prompt, trust.answersHere) {
        case (.folder, true): "Its own hooks and MCP servers run once trusted"
        case (.folder, false): "Answer in the terminal: trusting is saved in your Codex settings"
        case (.hooks, _): "Answer in the terminal: Codex asks before it runs new hooks"
        }
        return CardText.plain(line + " · " + session.projectPath, maxLength: AppModel.Limits.summary)
    }

    /// Our own words, plus the session's sanitized task where it helps.
    static func reason(_ kind: AttentionKind, session: SessionInfo, stuckAfter: TimeInterval) -> String {
        let task = session.task.map { CardText.plain($0, maxLength: AppModel.Limits.task) } ?? ""
        let line: String = switch kind {
        case .approval, .question: "Waiting for your answer"
        case .errored: "Stopped with an error"
        case .loginRequired: "The agent’s login expired"
        case .limitReached: "Usage limit reached"
        case .needsTerminal: "Stuck on a screen Mission Control doesn’t recognise"
        case .finished: "Finished its turn"
        case .stuck: "No update for over \(max(1, Int(stuckAfter / 60))) min"
        }
        let full = task.isEmpty ? line : line + " · " + task
        return CardText.plain(full, maxLength: AppModel.Limits.summary)
    }
}
