import Foundation
import MCProtocol

/// The project summary, sanitized once for display.
public struct SummaryCardModel: Equatable, Sendable {
    public let body: String
    public let generatedAt: Date
    /// The short git sha it was made from, when known.
    public let sha: String?

    init(_ summary: ProjectSummary) {
        body = SupervisorText.multiline(summary.body, maxLength: SupervisorText.Limits.summary)
        generatedAt = summary.generatedAt
        sha = summary.headSha.map(SupervisorText.shortSha).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// One idea, recommendation, opinion or question, sanitized once for display.
public struct IdeaCardModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let kind: SupervisorIdea.Kind
    public let status: SupervisorIdea.Status
    public let title: String
    public let rationale: String
    public let businessLogic: Bool
    public let createdAt: Date
    /// What "Start session" starts with: the proposed prompt, else the title and rationale.
    public let startPrompt: String
    /// No sanitizer limit changed `startPrompt` (`SupervisorText.multilineResult`); else it
    /// is never started.
    public let startPromptIntact: Bool
    /// The session the host recorded as started from this idea: never startable again.
    public let started: ProposalStart?

    init(_ idea: SupervisorIdea) {
        id = idea.id
        kind = idea.kind
        status = idea.status
        title = SupervisorText.line(idea.title, maxLength: SupervisorText.Limits.title)
        rationale = SupervisorText.multiline(idea.rationale, maxLength: SupervisorText.Limits.rationale)
        businessLogic = idea.businessLogic
        createdAt = idea.createdAt
        started = idea.started
        let limit = SupervisorText.Limits.prompt
        let proposed = idea.proposedPrompt
            .map { SupervisorText.multilineResult($0, maxLength: limit) }
            .flatMap { $0.text.isEmpty ? nil : $0 }
        let start = proposed ?? SupervisorText.multilineResult(idea.title + "\n\n" + idea.rationale, maxLength: limit)
        startPrompt = start.text
        startPromptIntact = !start.capped
    }

    /// Newest first; equal times keep a stable order.
    static func newestFirst(_ a: IdeaCardModel, _ b: IdeaCardModel) -> Bool {
        a.createdAt != b.createdAt ? a.createdAt > b.createdAt : a.id.uuidString < b.id.uuidString
    }
}

/// One message of the project thread, sanitized once for display.
public struct ThreadBubbleModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let role: ThreadMessage.Role
    public let body: String
    public let at: Date
    public let ideaId: UUID?
    /// A session the supervisor proposes from this message; only its own messages carry one.
    public let proposal: SessionProposalModel?
    /// Images it proposes as the project's logo, for the user to pick from.
    public let logoProposal: LogoProposalModel?
    /// A message it proposes to send to a session, for the user to confirm.
    public let replyProposal: ReplyProposalModel?
    /// Leftovers it proposes to remove from the Studio's disk, for the user to confirm.
    public let cleanup: CleanupProposalModel?
    /// A git action, note, session control or request review it proposes (v2 cards).
    public let actions: ActionProposals
    /// The session the host recorded as started from its proposal: never startable again.
    public let started: ProposalStart?
    /// The host recorded its proposed message as sent (a standing grant sent it): never sent again.
    public let replySent: Bool
    /// The supervisor's proposal, as sent: the assistant's cards are drawn from it and its record.
    public let action: ThreadAction?

    init(_ message: ThreadMessage) {
        id = message.id
        role = message.role
        body = SupervisorText.multiline(message.body, maxLength: SupervisorText.Limits.message)
        at = message.at
        ideaId = message.ideaId
        let action = message.role == .supervisor ? message.action : nil
        self.action = action
        proposal = action.flatMap(SessionProposalModel.init)
        logoProposal = action.flatMap { LogoProposalModel($0, projectPath: message.projectPath) }
        replyProposal = action.flatMap(ReplyProposalModel.init)
        cleanup = action.flatMap(CleanupProposalModel.init)
        actions = ActionProposals(action, projectPath: message.projectPath, started: message.started != nil)
        started = proposal == nil ? nil : message.started
        replySent = replyProposal != nil && message.started != nil
    }
}

/// Images the supervisor proposes as the project's logo, checked and decoded once. Only a
/// proposal: the user's click on one sets it.
public struct LogoProposalModel: Equatable, Sendable {
    public let choices: [LogoChoiceModel]

    /// Nil for another action, another project's, or one without a usable image.
    init?(_ action: ThreadAction, projectPath: String) {
        guard case .chooseProjectLogo(projectPath, let candidates) = action else { return nil }
        choices = LogoChoiceModel.choices(candidates, limit: ProjectLogoLimits.maxProposed)
        guard !choices.isEmpty else { return nil }
    }
}

/// A message the supervisor proposes to send to a session, sanitized once: what is shown is
/// exactly what the user's confirmation sends.
public struct ReplyProposalModel: Equatable, Sendable {
    public let sessionId: String
    public let text: String
    /// No sanitizer limit changed `text` (`SupervisorText.multilineResult`); else never sent.
    public let intact: Bool

    /// Nil for another action, or one with nothing to send.
    init?(_ action: ThreadAction) {
        guard case .replyToSession(let sessionId, let raw) = action else { return nil }
        let result = SupervisorText.multilineResult(raw, maxLength: SupervisorText.Limits.prompt)
        guard !result.text.isEmpty else { return nil }
        self.sessionId = sessionId
        text = result.text
        intact = !result.capped
    }
}

/// A session the supervisor proposes in the thread, sanitized once. Only a proposal: the
/// user picks the permission mode, and that starts it.
public struct SessionProposalModel: Equatable, Sendable {
    public let ideaId: UUID?
    public let prompt: String
    /// No sanitizer limit changed `prompt` (`SupervisorText.multilineResult`); else never started.
    public let intact: Bool

    /// Nil for an action that is not a session, or one with nothing to start.
    init?(_ action: ThreadAction) {
        guard case .startSession(let ideaId, let raw) = action else { return nil }
        let result = SupervisorText.multilineResult(raw, maxLength: SupervisorText.Limits.prompt)
        guard !result.text.isEmpty else { return nil }
        self.ideaId = ideaId
        prompt = result.text
        intact = !result.capped
    }
}

/// What a "Start session" picker starts: an idea card, or a thread message's proposal.
public enum StartTarget: Hashable, Sendable {
    case idea(UUID)
    case message(UUID)
}

/// The supervisor state pill in the page header.
public struct BudgetPillModel: Equatable, Sendable {
    public enum Tone: Sendable {
        case success, warning, neutral, danger
    }

    public let state: SupervisorBudget.State
    public let label: String
    public let tone: Tone
    /// Why the state is what it is, sanitized (the pill's tooltip).
    public let reason: String

    init(_ budget: SupervisorBudget) {
        state = budget.state
        let spent = SupervisorText.dollars(budget.spentUSD) + " of " + SupervisorText.dollars(budget.monthlyCapUSD)
        switch budget.state {
        case .active: (label, tone) = ("Active", .success)
        // Amber: past the warning line, so the hard stop is near. Work the user asks for runs.
        case .limited: (label, tone) = ("Limited · " + spent, .warning)
        case .stopped: (label, tone) = ("Stopped", .danger)
        case .notConfigured: (label, tone) = ("Not configured", .neutral)
        }
        let why = budget.reason.map { SupervisorText.line($0, maxLength: SupervisorText.Limits.reason) } ?? ""
        reason = why.isEmpty ? spent + " this month" : why
    }

    /// The supervisor may do on-demand work (refresh, ideas, replies).
    var allowsWork: Bool {
        state == .active || state == .limited
    }
}

extension SupervisorIdea.Kind {
    var label: String {
        switch self {
        case .idea: "Idea"
        case .recommendation: "Recommendation"
        case .opinion: "Opinion"
        case .question: "Question"
        }
    }

    var symbol: String {
        switch self {
        case .idea: "lightbulb"
        case .recommendation: "wrench.and.screwdriver"
        case .opinion: "text.bubble"
        case .question: "questionmark.bubble"
        }
    }
}
