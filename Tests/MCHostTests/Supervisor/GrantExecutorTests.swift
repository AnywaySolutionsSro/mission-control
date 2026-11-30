import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A supervisor with grants switched on, whose engine the test plays: every request a grant
/// sends is recorded, and a brief's start is claimed and recorded as the engine would.
final class GrantRig: Sendable {
    let service: SupervisorService
    let store: Store
    let project: TempProject
    let clock = TestDate()
    let logs = SupervisorLogs()
    /// What the fake engine received, and what it answers to a session's message or control.
    let received = SupervisorLogs.Box<[ClientMessage]>([])
    let answer = SupervisorLogs.Box<[ServerMessage]>([])
    /// The sessions the app reports, by id.
    let sessionStates = SupervisorLogs.Box<[String: SessionStatus]>([:])
    /// Whether the project list answers, how many asked, and whether it lists the project.
    let gate = SupervisorLogs.Box<(open: Bool, asked: Int, listed: Bool)>((true, 0, true))
    /// Runs inside the fake engine before it handles each request: a click racing the grant.
    let during = SupervisorLogs.Box<(@Sendable (ClientMessage) async -> Void)?>(nil)
    /// Runs after a brief's start passed its claim and before its session is recorded.
    let afterClaim = SupervisorLogs.Box<(@Sendable () async -> Void)?>(nil)
    /// When set, a brief's start is refused with this before it reaches the claim.
    let startAnswer = SupervisorLogs.Box<[ServerMessage]?>(nil)
    private let link = SupervisorLogs.Box<SupervisorService?>(nil)
    private let started = SupervisorLogs.Box<Int>(0)
    private let ownsProject: Bool

    init(store: Store? = nil, project shared: TempProject? = nil, enabled: Bool = true) throws {
        project = try shared ?? TempProject()
        ownsProject = shared == nil
        self.store = try store ?? Store(path: ":memory:")
        let (path, gate, clock, logs, received, answer, link, started, states, during, startAnswer, afterClaim) =
            (project.info, gate, clock, logs, received, answer, link, started, sessionStates, during, startAnswer, afterClaim)
        var app = SupervisorAppAccess()
        app.sessionState = { id in
            states.withLock { $0[id] }.map {
                SupervisorSessionState(
                    session: SessionInfo(id: id, name: id, projectPath: path.path, status: $0, lastActivity: clock.now, task: nil),
                    mcp: [], pendingApprovals: 0, needsLogin: false, models: [], effort: nil)
            }
        }
        let grants = GrantRequests(send: { request, grant in
            received.withLock { $0.append(request) }
            if let hook = during.withLock({ $0 }) { await hook(request) }
            guard let service = link.withLock({ $0 }) else { return answer.withLock { $0 } }
            guard case .startSession(let projectPath, _, _, _, _, _, _, _, let origin?, _) = request else {
                // As the engine: a message or a control asks whether the grant may still act.
                guard await service.grantMayAct(grant) else { return [.error(SupervisorService.grantEnded)] }
                return answer.withLock { $0 }
            }
            if let refused = startAnswer.withLock({ $0 }) { return refused }
            // As the engine: the start uses the grant's claim, then is recorded once its session runs.
            if let refusal = await service.startRefusal(origin, projectPath: projectPath, grant: grant) { return [.error(refusal)] }
            if let hook = afterClaim.withLock({ $0 }) { await hook() }
            let id = "s-grant-" + String(started.withLock { $0 += 1; return $0 })
            await service.recordStart(origin, sessionId: id, projectPath: projectPath)
            return []
        }, interrupt: { session in
            received.withLock { $0.append(.interrupt(sessionId: session)) }
            return []
        })
        service = SupervisorService(
            store: self.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: enabled),
            projects: {
                gate.withLock { $0.asked += 1 }
                while !gate.withLock({ $0.open }) { await Task.yield() }
                return gate.withLock { $0.listed } ? [path] : []
            },
            timeline: { _ in [] }, app: app, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { clock.now },
            calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } }, grants: grants)
        link.withLock { $0 = service }
    }

    var path: String { project.root.path }
    var proposals: ProposalStore { ProposalStore(store: store) }
    var grantStore: GrantStore { GrantStore(store: store) }
    var sent: [ClientMessage] { received.withLock { $0 } }

    /// The user's grant, given through the service as a client on the Studio gives it.
    @discardableResult
    func give(_ scope: SupervisorGrant.Scope, goal: UUID? = nil, hours: Int = 2) async throws -> SupervisorGrant {
        let draft = try #require(GrantDraft(scope: scope, projectPath: path, goalId: goal, durationSeconds: hours * 3_600))
        #expect(await service.handle(.giveGrant(draft: draft), client: nil) == [])
        return try #require(try grantStore.live(now: clock.now).first { $0.scope == scope })
    }

    /// A Claude Code brief that names no model or effort, with no step.
    func brief(_ prompt: String = "Do the step", mode: PermissionMode = .plan, isolation: SessionIsolation = .worktree,
               step: UUID? = nil) -> SessionBrief {
        SessionBrief(title: "Step", prompt: prompt, workflow: .implement, agent: .claude, model: nil, effort: nil,
                     mode: mode, isolation: isolation, stepId: step)!
    }

    /// A supervisor message proposing `action`, stored and recorded as a run stores it; then
    /// whatever a grant does with it has finished.
    @discardableResult
    func propose(_ action: ThreadAction) async throws -> ThreadMessage {
        let message = ThreadMessage(
            id: UUID(), projectPath: path, role: .supervisor, body: "Here it is", at: clock.now, ideaId: nil, action: action)
        try SupervisorStore(store: store).insert(message, runId: nil)
        await service.recordProposal(of: message, thread: path)
        await service.waitForGrants()
        return message
    }

    func record(of message: ThreadMessage) throws -> SupervisorProposal? {
        try proposals.records(messages: [message.id]).first?.proposal
    }

    func audit() throws -> [AuditEntry] {
        try AuditStore(store: store).latest(limit: 100)
    }

    func open() async -> OutboxRecorder {
        let recorder = OutboxRecorder()
        _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
        _ = await service.handle(.openGrants, client: recorder.outbox)
        return recorder
    }

    func cleanup() {
        if ownsProject { project.cleanup() }
    }
}

func withGrantRig(
    store: Store? = nil, project: TempProject? = nil, enabled: Bool = true, _ body: (GrantRig) async throws -> Void
) async throws {
    let rig = try GrantRig(store: store, project: project, enabled: enabled)
    defer { rig.cleanup() }
    try await body(rig)
}

/// `GrantExecutor.perform`, the one place that acts without a click (assistant spec §7.3).
@Suite(.timeLimit(.minutes(1))) struct GrantExecutorTests {
    static let sessions = SupervisorGrant.Scope.startSessions(max: 2, modes: [.plan], worktreeOnly: true)

    @Test func aCoveredBriefStartsOneSessionAndIsShownAsDoneUnderTheGrant() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(Self.sessions)
            let client = await rig.open()
            let message = try await rig.propose(.startBrief(rig.brief()))
            let proposal = try #require(try rig.record(of: message))
            #expect(rig.sent == [.startSession(
                projectPath: rig.path, prompt: "Do the step", permissionMode: .plan, agent: .claude, isolation: .worktree,
                origin: StartOrigin(proposal: proposal.id), title: "Step")])
            #expect(proposal.state == .done && proposal.doneBy == .grant(grant.id))
            #expect(await client.waitFor { $0.contains(.proposalUpdated(proposal)) })
            // Audited before it acted, and counted.
            let used = try #require(try rig.audit().first { $0.kind == .used })
            #expect(used.grantId == grant.id && used.proposalId == proposal.id)
            #expect(try rig.grantStore.live(now: rig.clock.now).first?.uses == 1)
            // The session carries the "by Supervisor" chip on every client.
            #expect(await rig.service.grantsState().sessions == ["s-grant-1"])
            client.stop()
        }
    }

    @Test func nothingIsSentWhenTheAuditRowCannotBeWritten() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(Self.sessions)
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER audit_fails BEFORE INSERT ON supervisor_audit WHEN NEW.kind = 'used' BEGIN SELECT RAISE(ABORT, 'full'); END")
            let message = try await rig.propose(.startBrief(rig.brief()))
            #expect(rig.sent.isEmpty)
            #expect(try rig.record(of: message)?.state == .open)
            #expect(try rig.grantStore.live(now: rig.clock.now).first { $0.id == grant.id }?.uses == 0)
        }
    }

    @Test func theThirdOfThreeIsACardWhenTheGrantAllowsTwo() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            var states: [SupervisorProposal.State] = []
            for index in 0..<3 {
                let message = try await rig.propose(.startBrief(rig.brief("Step \(index)")))
                states.append(try #require(try rig.record(of: message)).state)
            }
            #expect(states == [.done, .done, .open])
            #expect(rig.sent.count == 2)
        }
    }

    @Test func aBriefTheGrantDoesNotCoverStaysACard() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            let uncovered: [SessionBrief] = [
                rig.brief(mode: .rules), rig.brief(isolation: .sameCheckout),
                SessionBrief(title: "S", prompt: "p", workflow: .implement, agent: .codex, model: nil, effort: nil, mode: .plan,
                             isolation: .worktree, stepId: nil)!,
                SessionBrief(title: "S", prompt: "p", workflow: .implement, agent: .claude, model: "opus", effort: "high",
                             mode: .plan, isolation: .worktree, stepId: nil)!,
            ]
            for brief in uncovered {
                let message = try await rig.propose(.startBrief(brief))
                #expect(try rig.record(of: message)?.state == .open)
            }
            // A batch, and the global thread, are always cards.
            let batch = try await rig.propose(.startBriefs([rig.brief("a"), rig.brief("b")]))
            #expect(try rig.record(of: batch)?.state == .open)
            #expect(rig.sent.isEmpty)
        }
    }

    @Test func aRevokeWhileTheGateIsAskedStopsTheUseBeforeItsRequest() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            rig.gate.withLock { $0.open = false }
            let asked = rig.gate.withLock { $0.asked }
            let message = ThreadMessage(
                id: UUID(), projectPath: rig.path, role: .supervisor, body: "x", at: rig.clock.now, ideaId: nil,
                action: .startBrief(rig.brief()))
            try SupervisorStore(store: rig.store).insert(message, runId: nil)
            await rig.service.recordProposal(of: message, thread: rig.path)
            // The executor waits on the project list; the user revokes meanwhile.
            #expect(await eventually { rig.gate.withLock { $0.asked } > asked })
            #expect(await rig.service.handle(.revokeGrants(id: nil), client: nil) == [])
            rig.gate.withLock { $0.open = true }
            await rig.service.waitForGrants()
            #expect(rig.sent.isEmpty)
            #expect(try rig.record(of: message)?.state == .open)
            #expect(try rig.audit().allSatisfy { $0.kind != .used })
        }
    }

    @Test func aRevokedOrExpiredGrantIsNeverUsedAgain() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(Self.sessions, hours: 1)
            rig.clock.advance(by: 3_600)
            let message = try await rig.propose(.startBrief(rig.brief()))
            #expect(try rig.record(of: message)?.state == .open)
            #expect(rig.sent.isEmpty)
            // The expiry is audited once, dated when it ran out.
            #expect(try rig.audit().filter { $0.kind == .expired }.map(\.grantId) == [grant.id])
            await rig.service.sweepGrants()
            #expect(try rig.audit().filter { $0.kind == .expired }.count == 1)
        }
    }

    @Test func theAuditAndTheCountSurviveARestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mc-grants-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("host.sqlite").path
        let project = try TempProject()
        defer { project.cleanup() }
        var grantId = UUID()
        try await withGrantRig(store: try Store(path: file), project: project) { rig in
            grantId = try await rig.give(Self.sessions).id
            try await rig.propose(.startBrief(rig.brief("one")))
            try await rig.propose(.startBrief(rig.brief("two")))
        }
        // A new host on the same store: the grant is used up, and its trail is all there.
        try await withGrantRig(store: try Store(path: file), project: project) { rig in
            #expect(try rig.grantStore.live(now: rig.clock.now).first { $0.id == grantId }?.uses == 2)
            #expect(try rig.audit().map(\.kind) == [.used, .used, .given])
            let message = try await rig.propose(.startBrief(rig.brief("three")))
            #expect(try rig.record(of: message)?.state == .open)
            #expect(rig.sent.isEmpty)
            let activity = await rig.service.grantActivity()
            #expect(activity.map(\.kind) == [.used, .used, .given] && activity.allSatisfy { $0.grant.id == grantId })
        }
    }

    @Test func nothingIsOfferedToTheGrantsWhileTheyAreOff() async throws {
        try await withGrantRig(enabled: false) { rig in
            let draft = try #require(GrantDraft(scope: Self.sessions, projectPath: rig.path, durationSeconds: 3_600))
            #expect(await rig.service.handle(.giveGrant(draft: draft), client: nil) == [.error(SupervisorService.grantsOff)])
            // A grant already in the store does nothing while the switch is off.
            _ = try rig.grantStore.give(draft, id: UUID(), at: rig.clock.now)
            let message = try await rig.propose(.startBrief(rig.brief()))
            #expect(try rig.record(of: message)?.state == .open)
            #expect(await rig.service.grantVerdict(for: .startBrief(rig.brief()), project: rig.path) == .card)
            #expect(rig.sent.isEmpty)
        }
    }
}
