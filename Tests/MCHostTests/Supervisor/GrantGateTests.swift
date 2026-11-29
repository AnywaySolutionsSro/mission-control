import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The pure gate: a proposal stays a card unless a live grant the user gave covers exactly
/// that action, in that project, within its count, rate and time, while the budget is active.
@Suite struct GrantGateTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let project = "/projects/example"
    static let own = "session-own"
    static let theirs = "session-user"

    // MARK: Fixtures

    static func grant(
        _ scope: SupervisorGrant.Scope, id: UInt8 = 1, project: String = project, goal: UUID? = nil, created: Date = t0,
        hours: Double = 2, uses: Int = 0, revokedAt: Date? = nil
    ) -> SupervisorGrant {
        SupervisorGrant(
            id: uuid(id), scope: scope, projectPath: project, goalId: goal, createdAt: created,
            expiresAt: created.addingTimeInterval(hours * 3_600), uses: uses, revokedAt: revokedAt)!
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }

    static func brief(
        mode: PermissionMode = .plan, isolation: SessionIsolation = .worktree, agent: AgentKind? = .claude,
        model: String? = nil, effort: String? = nil, step: UUID? = nil
    ) -> SessionBrief {
        SessionBrief(
            title: "Look around", prompt: "Read the code and plan.", workflow: .plan, agent: agent, model: model,
            effort: effort, mode: mode, isolation: isolation, stepId: step)!
    }

    static func context(
        project: String? = project, ownSessions: @escaping (SupervisorGrant) -> Set<String> = { _ in [own] },
        goalOfStep: @escaping (UUID) -> UUID? = { _ in nil }, codexTrusted: Bool = false,
        defaultModel: String? = "standard", defaultEffort: String? = "high"
    ) -> GrantContext {
        GrantContext(
            project: project, ownSessions: ownSessions, goalOfStep: goalOfStep, codexTrusted: codexTrusted,
            defaultModel: defaultModel, defaultEffort: defaultEffort)
    }

    static let widestGrants: [SupervisorGrant] = [
        grant(.startSessions(max: 6, modes: [.plan, .rules], worktreeOnly: false), id: 1),
        grant(.messageOwnSessions(maxPerHour: 12), id: 2),
        grant(.controlOwnSessions, id: 3),
    ]

    static let everyAction: [ThreadAction] = [
        .startSession(ideaId: nil, prompt: "Go"),
        .chooseProjectLogo(projectPath: project, candidates: []),
        .replyToSession(sessionId: own, text: "Carry on"),
        .cleanUp(items: []),
        .gitAction(target: .project(path: project), action: .push),
        .saveNote(projectPath: project, text: "We ship on Fridays"),
        .sessionControl(sessionId: own, control: .interrupt, reason: "stuck"),
        .reviewDecision(decisionId: uuid(9), suggestion: .allow, reason: "safe"),
        .savePlan(PlanDraft(goalId: nil, goalTitle: "Goal", projectPath: project, steps: [], baseRevision: nil)),
        .startBrief(brief()),
        .startBriefs([brief()]),
        .retireNote(noteId: uuid(8), reason: "old", replacement: nil),
        .giveGrant(GrantDraft(scope: .controlOwnSessions, projectPath: project, durationSeconds: 3_600)!),
        .hookTest(agent: .codex, event: "Stop", command: "node ~/.codex/hooks/a.js", source: "~/.codex/hooks.json", sample: "{}"),
        .configChange(
            files: [ConfigFileChange(
                target: "claude-project-settings", displayPath: "~/p/.claude/settings.json", isNew: false, executable: false,
                diff: "", baseSHA256: nil, newSHA256: "")],
            backupFolder: "2026-11-29T10-42-07Z-1a2b3c4d", projectPath: project),
        .unknown,
    ]

    /// Exhaustive on purpose: a new `ThreadAction` case stops this file compiling until the
    /// property test below covers it.
    static func caseName(_ action: ThreadAction) -> String {
        switch action {
        case .startSession: "startSession"
        case .chooseProjectLogo: "chooseProjectLogo"
        case .replyToSession: "replyToSession"
        case .cleanUp: "cleanUp"
        case .gitAction: "gitAction"
        case .saveNote: "saveNote"
        case .sessionControl: "sessionControl"
        case .reviewDecision: "reviewDecision"
        case .savePlan: "savePlan"
        case .startBrief: "startBrief"
        case .startBriefs: "startBriefs"
        case .retireNote: "retireNote"
        case .giveGrant: "giveGrant"
        case .hookTest: "hookTest"
        case .configChange: "configChange"
        case .unknown: "unknown"
        }
    }

    static func evaluate(
        _ action: ThreadAction, project: String? = project, ownSessions: Set<String> = [own],
        grants: [SupervisorGrant] = widestGrants, usage: GrantUsage = GrantUsage(useTimes: [:]),
        budget: BudgetView = .active, enabled: Bool = true, now: Date = t0.addingTimeInterval(60)
    ) -> GrantGate.Verdict {
        evaluate(action, context: context(project: project, ownSessions: { _ in ownSessions }), grants: grants,
                 usage: usage, budget: budget, enabled: enabled, now: now)
    }

    static func evaluate(
        _ action: ThreadAction, context: GrantContext, grants: [SupervisorGrant] = widestGrants,
        usage: GrantUsage = GrantUsage(useTimes: [:]), budget: BudgetView = .active, enabled: Bool = true,
        now: Date = t0.addingTimeInterval(60)
    ) -> GrantGate.Verdict {
        GrantGate.evaluate(action, context: context, grants: grants, usage: usage, budget: budget, enabled: enabled, now: now)
    }

    static let start = ThreadAction.startBrief(brief())
    static let reply = ThreadAction.replyToSession(sessionId: own, text: "Carry on")
    static let interrupt = ThreadAction.sessionControl(sessionId: own, control: .interrupt, reason: "stuck")

    // MARK: What can be performed

    @Test func theFixtureCoversEveryCase() {
        #expect(Set(Self.everyAction.map(Self.caseName)).count == 16)
    }

    @Test func withGrantsDisabledEverythingIsACard() {
        for action in Self.everyAction {
            #expect(Self.evaluate(action, enabled: false) == .card)
        }
    }

    @Test func onlyThreeActionsCanEverBePerformed() {
        let performable = Self.everyAction.filter { Self.evaluate($0) != .card }.map(Self.caseName)
        #expect(Set(performable) == ["startBrief", "replyToSession", "sessionControl"])
    }

    @Test func eachPerformableActionNamesTheGrantThatCoversIt() {
        #expect(Self.evaluate(Self.start) == .perform(grantId: Self.uuid(1)))
        #expect(Self.evaluate(Self.reply) == .perform(grantId: Self.uuid(2)))
        #expect(Self.evaluate(Self.interrupt) == .perform(grantId: Self.uuid(3)))
        let compact = ThreadAction.sessionControl(sessionId: Self.own, control: .compact(instructions: nil), reason: "long")
        #expect(Self.evaluate(compact) == .perform(grantId: Self.uuid(3)))
    }

    @Test func aGrantOfOneScopeCoversNoOtherAction() {
        let onlyStarts = [Self.widestGrants[0]]
        #expect(Self.evaluate(Self.reply, grants: onlyStarts) == .card)
        #expect(Self.evaluate(Self.interrupt, grants: onlyStarts) == .card)
        #expect(Self.evaluate(Self.start, grants: [Self.widestGrants[1], Self.widestGrants[2]]) == .card)
        #expect(Self.evaluate(Self.start, grants: []) == .card)
    }

    @Test func ofSessionControlOnlyInterruptAndCompact() {
        let controls: [SessionControl] = [.setModel(model: "cheap", effort: nil), .stopTask(id: "t1"), .resume]
        for control in controls {
            #expect(Self.evaluate(.sessionControl(sessionId: Self.own, control: control, reason: "r")) == .card)
        }
    }

    @Test func aDecisionReviewIsAlwaysACard() {
        for suggestion: Verdict? in [nil, .allow, .deny] {
            let review = ThreadAction.reviewDecision(decisionId: Self.uuid(9), suggestion: suggestion, reason: "r")
            #expect(Self.evaluate(review) == .card)
        }
    }

    @Test func aBatchIsAlwaysACard() {
        #expect(Self.evaluate(.startBriefs([Self.brief()])) == .card)
        #expect(Self.evaluate(.startBriefs([Self.brief(), Self.brief()])) == .card)
    }

    // MARK: Briefs

    @Test func anAcceptEditsOrBypassBriefCannotExistAndARulesBriefNeedsRulesInTheGrant() {
        for mode: PermissionMode in [.acceptEdits, .bypass] {
            #expect(SessionBrief(
                title: "t", prompt: "p", workflow: .plan, agent: nil, model: nil, effort: nil, mode: mode,
                isolation: .worktree, stepId: nil) == nil)
        }
        let rules = ThreadAction.startBrief(Self.brief(mode: .rules))
        let planOnly = Self.grant(.startSessions(max: 6, modes: [.plan], worktreeOnly: false))
        #expect(Self.evaluate(rules, grants: [planOnly]) == .card)
        #expect(Self.evaluate(Self.start, grants: [planOnly]) == .perform(grantId: planOnly.id))
        let both = Self.grant(.startSessions(max: 6, modes: [.plan, .rules], worktreeOnly: false))
        #expect(Self.evaluate(rules, grants: [both]) == .perform(grantId: both.id))
        let rulesOnly = Self.grant(.startSessions(max: 6, modes: [.rules], worktreeOnly: false))
        #expect(Self.evaluate(Self.start, grants: [rulesOnly]) == .card)
    }

    @Test func aBriefOutsideAWorktreeIsACardWhenTheGrantSaysWorktreeOnly() {
        let worktreeOnly = Self.grant(.startSessions(max: 6, modes: [.plan], worktreeOnly: true))
        let inCheckout = ThreadAction.startBrief(Self.brief(isolation: .sameCheckout))
        #expect(Self.evaluate(inCheckout, grants: [worktreeOnly]) == .card)
        #expect(Self.evaluate(Self.start, grants: [worktreeOnly]) == .perform(grantId: worktreeOnly.id))
        let anywhere = Self.grant(.startSessions(max: 6, modes: [.plan], worktreeOnly: false))
        #expect(Self.evaluate(inCheckout, grants: [anywhere]) == .perform(grantId: anywhere.id))
    }

    // MARK: Whose and where

    @Test func anotherProjectIsACard() {
        for action in [Self.start, Self.reply, Self.interrupt] {
            #expect(Self.evaluate(action, project: "/projects/other") == .card)
            #expect(Self.evaluate(action, project: nil) == .card)
            #expect(Self.evaluate(action, project: Self.project + "/") == .card)
        }
    }

    @Test func aSessionTheUserStartedIsNeverMessagedOrControlled() {
        let reply = ThreadAction.replyToSession(sessionId: Self.theirs, text: "Carry on")
        let interrupt = ThreadAction.sessionControl(sessionId: Self.theirs, control: .interrupt, reason: "r")
        #expect(Self.evaluate(reply) == .card)
        #expect(Self.evaluate(interrupt) == .card)
        #expect(Self.evaluate(Self.reply, ownSessions: []) == .card)
        #expect(Self.evaluate(Self.interrupt, ownSessions: []) == .card)
    }

    // MARK: Count, rate and time

    @Test func theCountAndTheHourlyRateAreExact() {
        let three = { (uses: Int) in Self.grant(.startSessions(max: 3, modes: [.plan], worktreeOnly: false), uses: uses) }
        #expect(Self.evaluate(Self.start, grants: [three(2)]) == .perform(grantId: Self.uuid(1)))
        #expect(Self.evaluate(Self.start, grants: [three(3)]) == .card)
        #expect(Self.evaluate(Self.start, grants: [three(4)]) == .card)

        let twoAnHour = Self.grant(.messageOwnSessions(maxPerHour: 2), id: 2, hours: 3)
        let now = Self.t0.addingTimeInterval(7_200)
        let justInside = now.addingTimeInterval(-3_599)
        let justOutside = now.addingTimeInterval(-3_600)
        let one = GrantUsage(useTimes: [twoAnHour.id: [justInside, justOutside]])
        let two = GrantUsage(useTimes: [twoAnHour.id: [justInside, now]])
        #expect(Self.evaluate(Self.reply, grants: [twoAnHour], usage: one, now: now) == .perform(grantId: twoAnHour.id))
        #expect(Self.evaluate(Self.reply, grants: [twoAnHour], usage: two, now: now) == .card)
    }

    @Test func aUseDatedInTheFutureStillCountsAgainstTheRate() {
        let oneAnHour = Self.grant(.messageOwnSessions(maxPerHour: 1), id: 2)
        let now = Self.t0.addingTimeInterval(60)
        let skewed = GrantUsage(useTimes: [oneAnHour.id: [now.addingTimeInterval(86_400)]])
        #expect(Self.evaluate(Self.reply, grants: [oneAnHour], usage: skewed, now: now) == .card)
    }

    @Test func anotherGrantsUsesDoNotCount() {
        let oneAnHour = Self.grant(.messageOwnSessions(maxPerHour: 1), id: 2)
        let usage = GrantUsage(useTimes: [Self.uuid(7): [Self.t0]])
        #expect(Self.evaluate(Self.reply, grants: [oneAnHour], usage: usage) == .perform(grantId: oneAnHour.id))
    }

    @Test func oneSecondPastExpiryIsACard() {
        let grant = Self.grant(.controlOwnSessions, hours: 1)
        let expiry = grant.expiresAt
        #expect(Self.evaluate(Self.interrupt, grants: [grant], now: expiry.addingTimeInterval(-1)) == .perform(grantId: grant.id))
        #expect(Self.evaluate(Self.interrupt, grants: [grant], now: expiry) == .card)
        #expect(Self.evaluate(Self.interrupt, grants: [grant], now: expiry.addingTimeInterval(1)) == .card)
    }

    @Test func aGrantNotYetGivenIsACard() {
        let grant = Self.grant(.controlOwnSessions)
        #expect(Self.evaluate(Self.interrupt, grants: [grant], now: Self.t0.addingTimeInterval(-1)) == .card)
        #expect(Self.evaluate(Self.interrupt, grants: [grant], now: Self.t0) == .perform(grantId: grant.id))
    }

    @Test func aRevokedGrantIsACard() {
        let revoked = Self.grant(.controlOwnSessions, revokedAt: Self.t0.addingTimeInterval(30))
        #expect(Self.evaluate(Self.interrupt, grants: [revoked]) == .card)
        let revokedLater = Self.grant(.controlOwnSessions, revokedAt: Self.t0.addingTimeInterval(86_400))
        #expect(Self.evaluate(Self.interrupt, grants: [revokedLater]) == .card)
    }

    @Test func aLimitedOrStoppedBudgetIsACard() {
        for budget: BudgetView in [.limited, .stopped] {
            for action in [Self.start, Self.reply, Self.interrupt] {
                #expect(Self.evaluate(action, budget: budget) == .card)
            }
        }
    }

    @Test func theBudgetViewReadsEveryStateButActiveAsNotActive() {
        #expect(BudgetView(SupervisorBudget.State.active) == .active)
        #expect(BudgetView(SupervisorBudget.State.limited) == .limited)
        #expect(BudgetView(SupervisorBudget.State.stopped) == .stopped)
        #expect(BudgetView(SupervisorBudget.State.notConfigured) == .stopped)
    }

    @Test func ofSeveralCoveringGrantsTheOneEndingFirstIsUsed() {
        let scope = SupervisorGrant.Scope.controlOwnSessions
        let later = Self.grant(scope, id: 4, hours: 3)
        let sooner = Self.grant(scope, id: 5, hours: 1)
        let twinOfSooner = Self.grant(scope, id: 6, hours: 1)
        #expect(Self.evaluate(Self.interrupt, grants: [later, twinOfSooner, sooner]) == .perform(grantId: sooner.id))
    }

    // MARK: The agent, the goal and the cost

    @Test func aBriefNotExplicitlyForClaudeIsACardUnlessTheFolderIsTrustedForCodex() {
        for agent: AgentKind? in [.codex, nil] {
            let start = ThreadAction.startBrief(Self.brief(agent: agent))
            #expect(Self.evaluate(start, context: Self.context()) == .card)
            #expect(Self.evaluate(start, context: Self.context(codexTrusted: true)) == .perform(grantId: Self.uuid(1)))
        }
        #expect(Self.evaluate(Self.start, context: Self.context(codexTrusted: false)) == .perform(grantId: Self.uuid(1)))
    }

    @Test func aGrantForAGoalStartsOnlyThatGoalsSteps() {
        let goal = Self.uuid(30)
        let mine = Self.uuid(31)
        let other = Self.uuid(32)
        let grant = Self.grant(.startSessions(max: 6, modes: [.plan], worktreeOnly: false), goal: goal)
        let context = Self.context(goalOfStep: { $0 == mine ? goal : ($0 == other ? Self.uuid(33) : nil) })
        #expect(Self.evaluate(.startBrief(Self.brief(step: mine)), context: context, grants: [grant]) == .perform(grantId: grant.id))
        #expect(Self.evaluate(.startBrief(Self.brief(step: other)), context: context, grants: [grant]) == .card)
        #expect(Self.evaluate(.startBrief(Self.brief(step: Self.uuid(34))), context: context, grants: [grant]) == .card)
        #expect(Self.evaluate(.startBrief(Self.brief(step: nil)), context: context, grants: [grant]) == .card)
        let anyGoal = Self.grant(.startSessions(max: 6, modes: [.plan], worktreeOnly: false))
        #expect(Self.evaluate(.startBrief(Self.brief(step: other)), context: context, grants: [anyGoal]) == .perform(grantId: anyGoal.id))
    }

    @Test func aBriefThatRaisesTheCostAboveTheProjectDefaultIsACard() {
        let context = Self.context(defaultModel: "standard", defaultEffort: "high")
        let performs: [SessionBrief] = [
            Self.brief(), Self.brief(model: "standard"), Self.brief(effort: "high"), Self.brief(effort: "low"),
            Self.brief(model: "standard", effort: "medium"),
        ]
        for brief in performs {
            #expect(Self.evaluate(.startBrief(brief), context: context) == .perform(grantId: Self.uuid(1)))
        }
        let cards: [SessionBrief] = [
            Self.brief(model: "bigger"), Self.brief(model: "smaller"), Self.brief(effort: "xhigh"), Self.brief(effort: "max"),
            Self.brief(effort: "ultracode"), Self.brief(model: "bigger", effort: "low"),
        ]
        for brief in cards {
            #expect(Self.evaluate(.startBrief(brief), context: context) == .card)
        }
    }

    @Test func withoutAKnownDefaultOnlyABriefThatNamesNothingCanStart() {
        let context = Self.context(defaultModel: nil, defaultEffort: nil)
        #expect(Self.evaluate(Self.start, context: context) == .perform(grantId: Self.uuid(1)))
        #expect(Self.evaluate(.startBrief(Self.brief(model: "standard")), context: context) == .card)
        #expect(Self.evaluate(.startBrief(Self.brief(effort: "low")), context: context) == .card)
        let unranked = Self.context(defaultEffort: "ultracode")
        #expect(Self.evaluate(.startBrief(Self.brief(effort: "ultracode")), context: unranked) == .perform(grantId: Self.uuid(1)))
        #expect(Self.evaluate(.startBrief(Self.brief(effort: "low")), context: unranked) == .card)
    }

    @Test func ownSessionsAreAskedPerGrant() {
        let first = Self.grant(.controlOwnSessions, id: 4, hours: 1)
        let second = Self.grant(.controlOwnSessions, id: 5, hours: 3)
        let context = Self.context(ownSessions: { $0.id == second.id ? [Self.own] : [] })
        #expect(Self.evaluate(Self.interrupt, context: context, grants: [first, second]) == .perform(grantId: second.id))
        let none = Self.context(ownSessions: { _ in [] })
        #expect(Self.evaluate(Self.interrupt, context: none, grants: [first, second]) == .card)
        #expect(Self.evaluate(Self.reply, context: none) == .card)
    }
}
