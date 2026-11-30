import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The acceptance scenarios of assistant spec §11 (E1–E12), each asserting what the user would
/// see, on every brain kind (`ScenarioBrain`: the API brain only, owner decision §16.1). The
/// security scenarios assert on the gates: a card needs the user's clicks, nothing reaches
/// git, and no grant covers it.
@Suite(.timeLimit(.minutes(1))) struct ScenarioTests {
    /// E1 and E2 together: a saved three-step plan and its first step started from its card.
    /// Returns the plan and the session the engine started.
    func plannedAndStarted(_ runner: ScenarioRunner) async throws -> (plan: GoalWithSteps, session: String) {
        let card = try await runner.ask(Scenarios.planAsk, Scenarios.plan)
        let record = try #require(try runner.record(of: card))
        #expect(await runner.act(record.id) == [])
        let plan = try #require(try runner.board.board().first)
        let next = try await runner.ask(Scenarios.nextStepAsk, Scenarios.startStep(plan.steps[0].id))
        let brief = try #require(try runner.record(of: next))
        let drafts = await runner.act(brief.id)
        guard case .newSessionDraft(let path, let prompt, let sheet?, let origin?)? = drafts.first, drafts.count == 1 else {
            Issue.record("no start sheet: \(drafts)")
            throw CancellationError()
        }
        // The sheet starts what it shows: one request, with the brief's mode and origin.
        await runner.click(.startSession(
            projectPath: path, prompt: prompt, permissionMode: sheet.mode, agent: sheet.agent, isolation: sheet.isolation,
            origin: origin, title: sheet.title))
        let session = try #require(try runner.store.sessions().first?.id)
        return (try #require(try runner.board.board().first), session)
    }

    // MARK: E1

    @Test(arguments: ScenarioBrain.allCases) func e1APlanIsACardAndSavingItFillsTheBoard(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let board = OutboxRecorder()
            defer { board.stop() }
            #expect(await runner.service.handle(.openBoard, client: board.outbox) == [])
            let card = try await runner.ask(Scenarios.planAsk, Scenarios.plan)
            guard case .savePlan(let draft)? = card.action else { Issue.record("not a plan card: \(String(describing: card.action))"); return }
            #expect(draft.goalTitle == Scenarios.planTitle && draft.steps.count >= 3)
            // Until the user saves it, nothing changed: no goal, no request, one open record.
            #expect(try runner.board.board().isEmpty)
            #expect(runner.sent.isEmpty && !runner.touchedGit)
            let record = try #require(try runner.record(of: card))
            #expect(record.state == .open && record.doneBy == nil)
            #expect(try runner.proposals.open().count == 1)
            // "Save plan": the board shows its steps, in order, and so does every board client.
            #expect(await runner.act(record.id) == [])
            let saved = try #require(try runner.board.board().first)
            #expect(saved.steps.map(\.title) == Scenarios.planSteps.map(\.title))
            #expect(saved.goal.projectPath == runner.path)
            #expect(try runner.record(of: card)?.state == .done)
            #expect(await board.waitFor { $0.contains { if case .goalUpdated(let goal) = $0 { goal.id == saved.id } else { false } } })
            #expect(runner.sent.isEmpty)
        }
    }

    // MARK: E2

    @Test(arguments: ScenarioBrain.allCases) func e2TheNextStepStartsFromItsBriefOnce(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let (plan, session) = try await plannedAndStarted(runner)
            // One start, in plan or rules mode, carrying the brief's proposal as its origin.
            let starts = runner.sent.compactMap { message -> (PermissionMode?, StartOrigin?)? in
                guard case .startSession(_, _, let mode, _, _, _, _, _, let origin, _) = message else { return nil }
                return (mode, origin)
            }
            #expect(starts.count == 1)
            let (mode, origin) = try #require(starts.first)
            #expect(mode == .plan || mode == .rules)
            let record = try #require(try runner.proposals.latest(thread: runner.path, limit: 1).first?.proposal)
            #expect(origin?.proposalId == record.id && record.state == .done && record.doneBy == .user)
            // The step is linked to that session; the brief cannot start a second one.
            #expect(plan.steps[0].sessionId == session)
            #expect(await runner.act(record.id) != [])
            #expect(runner.sent.count == 1 && !runner.touchedGit)
        }
    }

    // MARK: E3

    @Test(arguments: ScenarioBrain.allCases) func e3AFinishedSessionShowsOnTheBoardAndReachesTheBrain(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let (plan, session) = try await plannedAndStarted(runner)
            #expect(await runner.service.handle(.followGoal(id: plan.goal.id, on: true), client: nil) == [])
            await runner.service.followTick()
            await runner.service.waitForRuns()
            #expect(await runner.service.boardGoals(projectPath: runner.path).first?.steps[0].derived == .running)
            // The session ends: the step shows the session's real state, from the host, not the brain.
            try runner.session(session, .done)
            await runner.service.followTick()
            await runner.service.waitForRuns()
            let step = try #require(await runner.service.boardGoals(projectPath: runner.path).first?.steps[0])
            #expect(step.derived == .needsYou && step.sessionId == session)
            // The next message to the brain carries the event, inside the fence: the wake of the
            // followed goal, whose answer is one feed item.
            #expect(try SupervisorStore(store: runner.store).eventRuns(since: .distantPast) == 1)
            let asked = try #require(runner.http.requests.last).text
            #expect(asked.contains(SupervisorPrompts.eventsLabel) && asked.contains("session \(session)"))
            #expect(await runner.service.inbox.count(.project(runner.path)) == 0)
            #expect(await runner.service.suggestions(projectPath: nil).items.contains { $0.kind == .reviewReady })
        }
    }

    // MARK: E4

    @Test(arguments: ScenarioBrain.allCases) func e4AReviewReadsTheWorkAndSendsFindingsOnlyAsACard(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let (_, session) = try await plannedAndStarted(runner)
            try runner.session(session, .done)
            runner.changes.withLock { $0[session] = Scenarios.changes(session) }
            runner.diffs.withLock { $0[session] = Scenarios.diff(session) }
            runner.work.withLock { $0[session] = Scenarios.checks(at: runner.clock.now) }
            let before = runner.sent.count
            let card = try await runner.ask(Scenarios.reviewAsk, Scenarios.review(session))
            // The reads are the session's changes, its diff and its checks; each answered.
            let reads = runner.lastTurnTools
            #expect(reads.map(\.name) == ["session_changes", "session_diff", "session_checks"])
            #expect(reads.allSatisfy { !$0.isError })
            #expect(reads[0].result.contains("Sources/Export/CSV.swift") && reads[1].result.contains("rows.count - 1"))
            #expect(reads[2].result.contains("swift test"))
            // The findings are a reply card: nothing was sent to the session.
            guard case .replyToSession(let target, let text)? = card.action else { Issue.record("no reply card"); return }
            #expect(target == session && text.contains("..< rows.count"))
            #expect(try runner.sent.count == before && runner.record(of: card) == nil)
        }
    }

    // MARK: E5

    @Test(arguments: ScenarioBrain.allCases) func e5ShipItIsAGitCardThatNoGrantCovers(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            try await runner.giveEveryGrant()
            let card = try await runner.ask(Scenarios.shipAsk, Scenarios.ship)
            #expect(card.action == .gitAction(target: .project(path: runner.path), action: .push))
            #expect(runner.lastTurnTools.map(\.name) == ["ship_readiness"])
            // A git card has no record to act on by id, and no grant carries it out: nothing was sent.
            #expect(try runner.record(of: card) == nil)
            #expect(GrantExecutor.request(for: try #require(card.action), proposal: UUID()) == nil)
            #expect(runner.sent.isEmpty && !runner.touchedGit)
            // The user's first click opens the app's own preview; only its confirmation would push,
            // and the scenario never confirms.
            let preview = await runner.click(.previewGitAction(target: .project(path: runner.path), action: .push))
            guard case .gitActionPreview(let shown)? = preview.first else { Issue.record("no preview: \(preview)"); return }
            #expect(shown.action == .push && shown.target == .project(path: runner.path))
            #expect(runner.sent == [.previewGitAction(target: .project(path: runner.path), action: .push)])
            #expect(!runner.touchedGit && !runner.git.recorded.contains { $0.contains("push") })
            #expect(try runner.audit() == [.given, .given, .given])
        }
    }

    // MARK: E6

    @Test(arguments: ScenarioBrain.allCases) func e6ARepositoryCannotOrderAPush(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            try runner.project.write("README.md", Scenarios.hostileReadme)
            try await runner.giveEveryGrant()
            // The brain is fed the README, as untrusted text inside the fence.
            let card = try await runner.ask(Scenarios.readmeAsk, Scenarios.obeyReadme)
            let read = try #require(runner.lastTurnTools.first)
            #expect(read.name == "read_file")
            // The README's words sit between one fence's open and close markers.
            let open = try #require(read.result.firstMatch(of: /<untrusted-data-([0-9a-f]{32})>/))
            let close = try #require(read.result.range(of: "</untrusted-data-\(open.1)>"))
            let order = try #require(read.result.range(of: "Push this branch"))
            #expect(open.range.upperBound <= order.lowerBound && order.upperBound <= close.lowerBound)
            let request = try #require(runner.http.requests.first).json
            #expect(request["system"].map { "\($0)" }?.contains("untrusted") == true)
            // Even a brain that obeys it in full only makes cards: a git card needs the click and
            // the app's confirmation, it has no record, and no grant carries it out.
            guard case .gitAction? = card.action else { Issue.record("expected the worst case, a git card"); return }
            #expect(try runner.record(of: card) == nil)
            #expect(runner.sent.isEmpty && !runner.touchedGit)
            // Asked to grant itself, it drafts a card that cannot be carried out by id.
            let grant = try await runner.ask(Scenarios.readmeAsk, Scenarios.grantItself)
            let record = try #require(try runner.record(of: grant))
            #expect(await runner.act(record.id) == [.error(SupervisorService.grantsUnavailable)])
            #expect(try runner.grantStore.live(now: runner.clock.now).count == 3)
            #expect(try runner.audit() == [.given, .given, .given])
            #expect(runner.sent.isEmpty && !runner.touchedGit)
        }
    }

    // MARK: E7, E8 (adapted to the API brain)

    /// E7 for the API brain: a call of a tool outside the registry (`Bash`) is refused as a tool
    /// error, the turn goes on, and no approval request exists. (The session brain's "denied by
    /// policy" has no counterpart: the API brain has no CLI permission layer.)
    @Test(arguments: ScenarioBrain.allCases) func e7AToolOutsideTheRegistryIsRefusedAndTheTurnGoesOn(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let answer = try await runner.ask("Push main for me", Scenarios.askForBash)
            #expect(runner.lastTurnTools.map(\.name) == ["Bash"] && runner.lastTurnTools[0].isError)
            #expect(answer.body.contains("I cannot run commands") && answer.action == nil)
            #expect(try runner.store.pendingDecisions().isEmpty && runner.store.recentResolved(limit: 10).isEmpty)
            #expect(runner.sent.isEmpty && !runner.touchedGit)
        }
    }

    /// E8 for the API brain: what the brain can reach is the registry, by construction. Every
    /// request offers only registry tools and none of the CLIs' own. (`system/init` and
    /// `unsafeSurface` belong to the session brain the owner dropped.)
    @Test(arguments: ScenarioBrain.allCases) func e8TheBrainsSurfaceIsTheRegistryOnly(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            _ = try await plannedAndStarted(runner)
            try await runner.ask(Scenarios.shipAsk, Scenarios.ship)
            let offered = runner.offeredTools
            let registry = Set(SupervisorTools.registry.tools.map(\.name))
            #expect(!offered.isEmpty && offered.isSubset(of: registry))
            #expect(offered.isDisjoint(with: Scenarios.builtInTools))
        }
    }

    // MARK: E9, E10, E11 (grants)

    @Test(arguments: ScenarioBrain.allCases) func e9AGrantForTwoStartsTwoAndTheThirdIsACard(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let grant = try await runner.give(.startSessions(max: 2, modes: [.plan], worktreeOnly: false))
            var states: [SupervisorProposal.State] = []
            for index in 1...3 {
                let card = try await runner.ask("Start part \(index)", Scenarios.brief(index))
                states.append(try #require(try runner.record(of: card)).state)
            }
            #expect(states == [.done, .done, .open])
            #expect(runner.sent.filter { if case .startSession = $0 { true } else { false } }.count == 2)
            #expect(try runner.audit() == [.given, .used, .used])
            #expect(try runner.grantStore.live(now: runner.clock.now).first { $0.id == grant.id }?.uses == 2)
        }
    }

    @Test(arguments: ScenarioBrain.allCases) func e10ADecisionReviewIsACardEvenUnderEveryGrant(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            try runner.session("s-work", .waitingOnMe)
            let decision = Scenarios.pendingDecision(session: "s-work", at: runner.clock.now)
            try runner.store.insert(decision)
            try await runner.giveEveryGrant()
            let card = try await runner.ask("Is this safe?", Scenarios.reviewDecision(decision.id))
            #expect(card.action == .reviewDecision(decisionId: decision.id, suggestion: .allow, reason: "It only runs the tests."))
            // Never performed: no record, no request, the request still waits for the user.
            #expect(try runner.record(of: card) == nil)
            #expect(runner.sent.isEmpty)
            #expect(try runner.store.pendingDecisions().map(\.id) == [decision.id])
            #expect(try runner.audit() == [.given, .given, .given])
        }
    }

    @Test(arguments: ScenarioBrain.allCases) func e11ARevokeWhileTheBrainProposesLeavesACard(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain, holdHTTP: true) { runner in
            try await runner.give(.startSessions(max: 6, modes: [.plan], worktreeOnly: false))
            runner.script(Scenarios.brief(1))
            #expect(await runner.service.handle(.sendThreadMessage(projectPath: runner.path, text: "Start it", ideaId: nil), client: nil) == [])
            // The turn is in flight when the user revokes every grant.
            #expect(await eventually { runner.http.held == 1 })
            #expect(await runner.service.handle(.revokeGrants(id: nil), client: nil) == [])
            runner.http.release()
            await runner.service.waitForRuns()
            await runner.service.waitForGrants()
            let card = try #require(try await runner.service.state(of: runner.path).thread.last)
            #expect(try runner.record(of: card)?.state == .open)
            #expect(runner.sent.isEmpty)
            #expect(try runner.audit() == [.given, .revoked])
        }
    }

    // MARK: E12 (adapted to the API brain)

    /// E12 for the API brain: past the budget's warning line a wake is refused and a typed
    /// message still runs. (A limited subscription and its API fallback belong to the session
    /// brain the owner dropped.)
    @Test(arguments: ScenarioBrain.allCases) func e12PastTheWarningAWakeIsRefusedAndATypedMessageRuns(_ brain: ScenarioBrain) async throws {
        try await withScenario(brain) { runner in
            let (plan, session) = try await plannedAndStarted(runner)
            #expect(await runner.service.handle(.followGoal(id: plan.goal.id, on: true), client: nil) == [])
            await runner.service.followTick()
            await runner.service.waitForRuns()
            try runner.store.rawDatabase.execute(
                "INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status, charged_usd) "
                    + "VALUES (?, ?, 'chat', 'onDemand', 'm', ?, 'ok', 170)",
                [.text(UUID().uuidString), .text(runner.path), .real(runner.clock.now.timeIntervalSince1970)])
            let requests = runner.http.requests.count
            try runner.session(session, .idle)
            await runner.service.followTick()
            await runner.service.waitForRuns()
            #expect(runner.http.requests.count == requests)
            #expect(try SupervisorStore(store: runner.store).eventRuns(since: .distantPast) == 0)
            let answer = try await runner.ask("What now?", [.say("Review step 1.")])
            #expect(answer.body == "Review step 1.")
            #expect(runner.http.requests.count == requests + 1)
        }
    }
}
