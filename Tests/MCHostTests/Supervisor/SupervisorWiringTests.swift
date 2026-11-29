import Foundation
import MCCore
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

@Suite struct SupervisorStateBoundsTests {
    @Test func stateAlwaysFitsOneLine() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let body = String(repeating: "\"/", count: SupervisorService.maxThreadMessageBytes / 2)
            for index in 0..<40 {
                try ledger.insert(ThreadMessage(
                    id: UUID(), projectPath: h.path, role: .user, body: body,
                    at: Date(timeIntervalSince1970: Double(index)), ideaId: nil), runId: nil)
            }
            for index in 0..<40 {
                try ledger.insert(SupervisorIdea(
                    id: UUID(), projectPath: h.path, kind: .idea, title: "Idea \(index)",
                    rationale: String(repeating: "\"", count: 4096), proposedPrompt: String(repeating: "/", count: 4096),
                    businessLogic: false, status: .new, createdAt: Date(timeIntervalSince1970: Double(index))), runId: UUID())
            }
            let (recorder, replies) = await h.open()
            defer { recorder.stop() }
            let state = try #require(replies.first)
            #expect(ControlServer.encode(state) != nil)
            let value = try #require(state.projectStateValue)
            #expect(value.ideas.count == SupervisorService.maxStateIdeas)
            #expect(value.thread.count == 12)
            #expect(value.thread.last?.at == Date(timeIntervalSince1970: 39))
        }
    }

    @Test func oneClientOnTwoProjectsGetsOneBudget() async throws {
        let second = try TempProject(name: "second")
        defer { second.cleanup() }
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let service = SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { [h.project.info, second.info] }, timeline: { _ in [] }, runner: h.git, git: .fake, http: h.http,
            clock: { h.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        let recorder = OutboxRecorder()
        defer { recorder.stop() }
        _ = await service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
        _ = await service.handle(.openProject(projectPath: second.root.path), client: recorder.outbox)
        await service.reconfigure(budget: SupervisorBudgetConfig(monthlyCapUSD: 50, billingDay: 3))
        #expect(await recorder.waitFor { !$0.compactMap(\.budgetValue).isEmpty })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(recorder.messages.compactMap(\.budgetValue).count == 1)
    }
}

@Suite struct SupervisorWiringTests {
    @Test func engineWithoutASupervisorSaysSo() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.requestIdeas(projectPath: h.projectPath)) == [.error("supervisor not available")])
        }
    }

    @Test func controlServerRoutesRepliesAndLaterPushesToTheClient() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let http = FakeHTTP([.reply(Responses.text("Pushed summary"))])
        let project = ProjectInfo(name: "demo", path: harness.projectPath)
        let supervisor = SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: http,
            clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
            clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: harness.paths.root), review: ChangeReview.none, agentEnvironment: { [:] })
        let control = try ControlServer(engine: engine, path: harness.paths.controlSocket.path)
        try control.start()
        defer { control.stop() }
        let connection = try await UnixSocketClient.connect(path: harness.paths.controlSocket.path)
        try await send(ClientMessage.openProject(projectPath: harness.projectPath), on: connection)
        let state = try await readMessage(ServerMessage.self, from: connection)
        #expect(state?.projectStateValue?.projectPath == harness.projectPath)
        try await send(ClientMessage.refreshProjectSummary(projectPath: harness.projectPath), on: connection)
        let summary = try await readUntil(connection) { $0.summaryValue != nil }
        #expect(summary.summaryValue?.body == "Pushed summary")
        // The connection's end unsubscribes it, without waiting for a push to fail.
        #expect(await supervisor.subscriberCount == 1)
        await connection.close()
        #expect(await eventually { await supervisor.subscriberCount == 0 })
    }

    @Test func aGoneClientLosesEverySubscriptionAndOthersKeepTheirs() async throws {
        try await withService { h in
            let (gone, _) = await h.open()
            defer { gone.stop() }
            let (staying, _) = await h.open()
            defer { staying.stop() }
            await h.service.clientGone(gone.outbox.id)
            #expect(await h.service.subscriberCount == 1)
            await h.service.clientGone(UUID())
            #expect(await h.service.subscriberCount == 1)
        }
    }
}

/// S3's `SupervisorConfig` (the config file, edited in Settings) drives S1's budget.
@Suite struct SupervisorBudgetSettingsTests {
    func inputs(_ config: SupervisorConfig, spent: Double, hasKey: Bool = true) -> BudgetPolicy.Inputs {
        BudgetPolicy.Inputs(hasKey: hasKey, config: SupervisorBudgetConfig(config), spentUSD: spent)
    }

    @Test func theUsersOwnThresholdsDecide() {
        let config = SupervisorConfig(enabled: true, monthlyCapUSD: 120, warnUSD: 80, hardStopUSD: 110, billingDay: 9)
        let budget = SupervisorBudgetConfig(config)
        #expect(budget == SupervisorBudgetConfig(monthlyCapUSD: 120, billingDay: 9, enabled: true, warnUSD: 80, hardStopUSD: 110))
        #expect(budget.effectiveWarnUSD == 80)
        #expect(budget.effectiveHardStopUSD == 110)
        #expect(BudgetPolicy.state(inputs(config, spent: 79.99)).0 == .active)
        #expect(BudgetPolicy.state(inputs(config, spent: 80)).0 == .limited)
        #expect(BudgetPolicy.state(inputs(config, spent: 109.99)).0 == .limited)
        #expect(BudgetPolicy.state(inputs(config, spent: 110))
            == (.stopped, "hard stop reached: $110.00 of $110.00 spent; resumes next period"))
        #expect(BudgetPolicy.admit(inputs(config, spent: 100), origin: .onDemand, reservationUSD: 10.01)
            == .refuse("this request could pass the hard stop of $110.00"))
        #expect(BudgetPolicy.admit(inputs(config, spent: 100), origin: .onDemand, reservationUSD: 10) == .admit)
    }

    @Test func turnedOffNothingRunsEvenWithAKey() {
        let off = SupervisorConfig(enabled: false, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 1)
        #expect(BudgetPolicy.state(inputs(off, spent: 0)) == (.notConfigured, "the supervisor is turned off"))
        #expect(BudgetPolicy.admit(inputs(off, spent: 0), origin: .onDemand, reservationUSD: 0)
            == .refuse("the supervisor is turned off"))
        #expect(SupervisorBudgetConfig(.standard).enabled == false)
    }

    /// Settings accepts a cap above the plan's credit; spending never follows it there.
    @Test func noThresholdIsEverAboveTheCredit() {
        let generous = SupervisorBudgetConfig(
            SupervisorConfig(enabled: true, monthlyCapUSD: 1_000, warnUSD: 900, hardStopUSD: 950, billingDay: 1))
        #expect(generous.effectiveCapUSD == 200)
        #expect(generous.effectiveHardStopUSD == 200)
        #expect(generous.effectiveWarnUSD == 200)
        let inverted = SupervisorBudgetConfig(monthlyCapUSD: 100, billingDay: 1, warnUSD: 90, hardStopUSD: 50)
        #expect(inverted.effectiveHardStopUSD == 50)
        #expect(inverted.effectiveWarnUSD == 50)
    }

    @Test func unusableThresholdsFallBackToTheCapsShares() {
        for bad in [Double.nan, .infinity, 0, -5] {
            let config = SupervisorBudgetConfig(monthlyCapUSD: 100, billingDay: 1, warnUSD: bad, hardStopUSD: bad)
            #expect(config.effectiveWarnUSD == 80)
            #expect(config.effectiveHardStopUSD == 95)
        }
        let noCap = SupervisorBudgetConfig(monthlyCapUSD: 0, billingDay: 1, warnUSD: 10, hardStopUSD: 20)
        #expect(noCap.effectiveWarnUSD == nil)
        #expect(noCap.effectiveHardStopUSD == nil)
    }

    @Test func noAPIKeyIsNoKey() async {
        #expect(await NoAPIKey().apiKey() == nil)
    }
}

/// The engine hands Settings' limits to the supervisor and tells every client its budget.
@Suite struct SupervisorEngineBudgetTests {
    struct Rig {
        let harness: EngineHarness
        let supervisor: SupervisorService
        let engine: HostEngine

        init() throws {
            let harness = try EngineHarness()
            let project = ProjectInfo(name: "demo", path: harness.projectPath)
            let supervisor = SupervisorService(
                store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(harness.config.supervisor),
                projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
                clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
            self.harness = harness
            self.supervisor = supervisor
            engine = HostEngine(
                store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
                tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
                notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
                clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: harness.paths.root), review: ChangeReview.none, agentEnvironment: { [:] })
        }
    }

    @Test func aNewSubscriberHearsTheBudgetAndEveryoneHearsItChange() async throws {
        let rig = try Rig()
        defer { rig.harness.cleanup() }
        let recorder = StreamRecorder(await rig.engine.subscribe(from: nil))
        defer { recorder.cancel() }
        #expect(await eventually { recorder.messages.compactMap(\.budgetValue).count == 1 })
        // The standard config is switched off.
        #expect(recorder.messages.compactMap(\.budgetValue).first?.state == .notConfigured)
        #expect(recorder.messages.compactMap(\.budgetValue).first?.reason == "the supervisor is turned off")

        var edited = rig.harness.config
        edited.supervisor = SupervisorConfig(enabled: true, monthlyCapUSD: 120, warnUSD: 80, hardStopUSD: 110, billingDay: 9)
        await rig.engine.reconfigure(edited, notifier: nil)
        #expect(await rig.engine.supervisorConfig == edited.supervisor)
        #expect(await rig.supervisor.budgetSnapshot().monthlyCapUSD == 120)
        #expect(await eventually { recorder.messages.compactMap(\.budgetValue).last?.state == .active })
        #expect(recorder.messages.compactMap(\.budgetValue).last?.monthlyCapUSD == 120)
    }

    @Test func theEngineListsItsProjects() async throws {
        try await withHarness { h in
            #expect(await h.engine.knownProjects() == [ProjectInfo(name: "demo", path: h.projectPath)])
        }
    }
}
