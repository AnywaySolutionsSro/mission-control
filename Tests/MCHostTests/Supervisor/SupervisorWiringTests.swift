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
            projects: { [h.project.info, second.info] }, timeline: { _ in [] }, runner: h.git, http: h.http,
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
            projects: { [project] }, timeline: { _ in [] }, runner: FakeGit(), http: http,
            clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
            clock: { harness.clock.now }, supervisor: supervisor)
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
