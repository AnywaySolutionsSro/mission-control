import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// W4-FIX bug 1: a session started from a supervisor proposal is recorded on the host, so
/// the proposal is never startable again (any client, any later page visit, any restart).
@Suite struct ProposalStartTests {
    static let at = Date(timeIntervalSince1970: 1_000)

    static func idea(_ id: UUID, path: String) -> SupervisorIdea {
        SupervisorIdea(
            id: id, projectPath: path, kind: .idea, title: "Cover reconnects", rationale: "Why", proposedPrompt: "Do it",
            businessLogic: false, status: .new, createdAt: at)
    }

    static func proposal(_ id: UUID, path: String, idea: UUID?, role: ThreadMessage.Role = .supervisor) -> ThreadMessage {
        ThreadMessage(
            id: id, projectPath: path, role: role, body: "Here is a session", at: at, ideaId: nil,
            action: .startSession(ideaId: idea, prompt: "Do it"))
    }

    // MARK: Store

    @Test func theThreadAndTheIdeasCarryTheirStart() throws {
        let ledger = SupervisorStore(store: try Store(path: ":memory:"))
        let (ideaId, carrier, plain, other) = (UUID(), UUID(), UUID(), UUID())
        try ledger.insert(Self.idea(ideaId, path: "/p"), runId: UUID())
        try ledger.insert(Self.proposal(carrier, path: "/p", idea: ideaId), runId: nil)
        try ledger.insert(Self.proposal(plain, path: "/p", idea: nil), runId: nil)
        try ledger.insert(Self.proposal(other, path: "/p", idea: nil), runId: nil)
        #expect(try ledger.thread(projectPath: "/p").allSatisfy { $0.started == nil })

        try ledger.recordStart(ideaId, kind: .idea, projectPath: "/p", sessionId: "s-1", at: Self.at)
        try ledger.recordStart(plain, kind: .message, projectPath: "/p", sessionId: "s-2", at: Self.at)
        // The first start is kept.
        try ledger.recordStart(plain, kind: .message, projectPath: "/p", sessionId: "s-3", at: Self.at)
        let thread = try ledger.thread(projectPath: "/p")
        #expect(thread.map(\.started?.sessionId) == ["s-1", "s-2", nil])
        #expect(try ledger.idea(id: ideaId)?.started == ProposalStart(sessionId: "s-1", at: Self.at))
        #expect(try ledger.openIdeas(projectPath: "/p").first?.started?.sessionId == "s-1")
        #expect(try ledger.allIdeas(projectPath: "/p").first?.idea.started?.sessionId == "s-1")
        #expect(try ledger.starts(projectPath: "/other").isEmpty)
        #expect(try ledger.message(id: other, projectPath: "/p")?.started == nil)
        #expect(try ledger.message(id: UUID(), projectPath: "/p") == nil)
    }

    @Test func aMalformedStartRowIsSkipped() throws {
        let store = try Store(path: ":memory:")
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_proposal_starts VALUES ('not-a-uuid', 'idea', '/p', 's', 1)")
        #expect(try SupervisorStore(store: store).starts(projectPath: "/p").isEmpty)
    }

    // MARK: Service

    @Test func aStartIsRecordedPushedAndThenRefused() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let (ideaId, carrier, plain, user) = (UUID(), UUID(), UUID(), UUID())
            try ledger.insert(Self.idea(ideaId, path: h.path), runId: UUID())
            try ledger.insert(Self.proposal(carrier, path: h.path, idea: ideaId), runId: nil)
            try ledger.insert(Self.proposal(plain, path: h.path, idea: nil), runId: nil)
            try ledger.insert(Self.proposal(user, path: h.path, idea: nil, role: .user), runId: nil)
            let (recorder, _) = await h.open()
            defer { recorder.stop() }

            let fromCard = StartOrigin(messageId: carrier, ideaId: ideaId)
            #expect(await h.service.startRefusal(fromCard, projectPath: h.path) == nil)
            await h.service.recordStart(fromCard, sessionId: "s-1", projectPath: h.path)
            #expect(await recorder.waitFor { messages in
                messages.contains { $0.threadValue?.id == carrier && $0.threadValue?.started?.sessionId == "s-1" }
                    && messages.contains { $0.ideaValue?.id == ideaId && $0.ideaValue?.started?.sessionId == "s-1" }
            })
            #expect(await h.service.startRefusal(fromCard, projectPath: h.path) == SupervisorService.alreadyStarted)
            // The idea card of the same idea, and the proposal alone, are started too.
            #expect(await h.service.startRefusal(StartOrigin(messageId: nil, ideaId: ideaId), projectPath: h.path) != nil)
            #expect(await h.service.startRefusal(StartOrigin(messageId: carrier, ideaId: nil), projectPath: h.path) != nil)
            #expect(await h.service.startRefusal(StartOrigin(messageId: plain, ideaId: nil), projectPath: h.path) == nil)

            // A user's message, another project's idea, and unknown ids are never recorded.
            await h.service.recordStart(StartOrigin(messageId: user, ideaId: UUID()), sessionId: "s-9", projectPath: h.path)
            await h.service.recordStart(StartOrigin(messageId: plain, ideaId: ideaId), sessionId: "s-9", projectPath: "/elsewhere")
            #expect(try ledger.starts(projectPath: h.path).count == 2)
            #expect(try ledger.starts(projectPath: "/elsewhere").isEmpty)
        }
    }

    /// Logged, never thrown; and a start whose starts cannot be read is refused (Z3 M2: it
    /// fails closed, as every other start path does).
    @Test func storeFailuresAreLoggedNotThrown() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("DROP TABLE supervisor_proposal_starts")
            let origin = StartOrigin(messageId: UUID(), ideaId: UUID())
            #expect(await h.service.startRefusal(origin, projectPath: h.path) == HostErrorText.storeFailure)
            await h.service.recordStart(origin, sessionId: "s", projectPath: h.path)
            #expect(h.logs.withLock { $0 }.filter { $0.hasPrefix("supervisor: re") }.count == 2)
        }
    }

    // MARK: Engine

    @Test func theEngineRecordsAStartFromAProposalAndRefusesASecond() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let project = ProjectInfo(name: "demo", path: harness.projectPath)
        let supervisor = SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
            clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config, clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: harness.paths.root), review: .none,
            runtime: ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: DriveScripts.drivers).0,
            agentEnvironment: { ["HOME": harness.base.appendingPathComponent("home").path] }, orphanProbe: DriveScripts.probe)
        let ledger = SupervisorStore(store: harness.store)
        let message = UUID()
        try ledger.insert(Self.proposal(message, path: harness.projectPath, idea: nil), runId: nil)
        let origin = StartOrigin(messageId: message, ideaId: nil)
        let start = ClientMessage.startSession(projectPath: harness.projectPath, prompt: "Do it", origin: origin)

        #expect(await engine.handle(start).isStarted)
        let session = try #require(try harness.store.sessions().first)
        #expect(try ledger.thread(projectPath: harness.projectPath).first?.started?.sessionId == session.id)
        #expect(await engine.handle(start) == [.error(SupervisorService.alreadyStarted)])
        #expect(try harness.store.sessions().count == 1)
        // Without an origin (New session), nothing is asked or recorded.
        #expect(await engine.handle(.startSession(projectPath: harness.projectPath, prompt: "Do it")).isStarted)
        #expect(try ledger.starts(projectPath: harness.projectPath).count == 1)
    }

    @Test func anEngineWithoutASupervisorStartsAndRecordsNothing() async throws {
        try await withHarness { h in
            let origin = StartOrigin(messageId: UUID(), ideaId: nil)
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, origin: origin)).isStarted)
            #expect((try? h.store.sessions().count) == 1)
        }
    }

    // MARK: Protocol

    @Test func startsTravelAndOlderPeersStillDecode() throws {
        let start = ProposalStart(sessionId: "s-1", at: Self.at)
        let message = Self.proposal(UUID(), path: "/p", idea: nil).with(started: start)
        let idea = Self.idea(UUID(), path: "/p").with(started: start)
        #expect(try LineCodec.decode(ThreadMessage.self, from: LineCodec.encode(message)) == message)
        #expect(try LineCodec.decode(SupervisorIdea.self, from: LineCodec.encode(idea)) == idea)
        let origin = ClientMessage.startSession(projectPath: "/p", prompt: nil, origin: StartOrigin(messageId: UUID(), ideaId: nil))
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(origin)) == origin)
        // A malformed start reads as none; the message and the idea still arrive.
        let badMessage = #"{"id":"\#(UUID())","projectPath":"/p","role":"user","body":"b","at":0,"started":{"sessionId":1}}"#
        #expect(try JSONDecoder().decode(ThreadMessage.self, from: Data(badMessage.utf8)).started == nil)
        let badIdea = #"""
        {"id":"\#(UUID())","projectPath":"/p","kind":"idea","title":"t","rationale":"r","businessLogic":false,
         "status":"new","createdAt":0,"started":"nope"}
        """#
        #expect(try JSONDecoder().decode(SupervisorIdea.self, from: Data(badIdea.utf8)).started == nil)
        #expect(Self.proposal(UUID(), path: "/p", idea: nil).with(started: nil).proposedIdeaId == nil)
        #expect(ThreadMessage(id: UUID(), projectPath: "/p", role: .user, body: "b", at: Self.at, ideaId: nil).proposedIdeaId == nil)
    }
}
