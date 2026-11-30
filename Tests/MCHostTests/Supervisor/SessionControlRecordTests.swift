import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A session control card pressed on a client: the host claims the message once, across
/// clients, and only the claim runs the control, as the control's own request.
@Suite(.timeLimit(.minutes(1))) struct SessionControlRecordTests {
    static func control(
        _ id: UUID, path: String, role: ThreadMessage.Role = .supervisor, _ control: SessionControl = .interrupt
    ) -> ThreadMessage {
        ThreadMessage(
            id: id, projectPath: path, role: role, body: "Here.", at: ProposalStartTests.at, ideaId: nil,
            action: .sessionControl(sessionId: "s-1", control: control, reason: "stuck"))
    }

    /// An engine with the service `h` as its supervisor, on a harness's fakes.
    static func engine(_ h: ServiceHarness, _ harness: EngineHarness) -> HostEngine {
        HostEngine(
            store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config, clock: { harness.clock.now }, supervisor: h.service, gitTools: .none, hookProcesses: FakeHookProcesses(),
            git: .none(hostRoot: harness.paths.root), review: .none,
            agentEnvironment: { ["PATH": "/usr/bin:/bin"] })
    }

    /// A session `id` of project `path` in the engine's store.
    static func session(_ id: String, in path: String, _ harness: EngineHarness, agent: AgentKind = .claude) throws {
        try harness.store.upsert(SessionInfo(
            id: id, name: id, projectPath: path, status: .idle, lastActivity: harness.clock.now, task: nil, agent: agent))
    }

    static let claimed = ClaimedControl(sessionId: "s-1", control: .interrupt)
    static let already = Result<ClaimedControl, ToolRefusal>.failure(ToolRefusal(SupervisorService.alreadyControlled))
    static let unknown = Result<ClaimedControl, ToolRefusal>.failure(ToolRefusal(SupervisorService.unknownControl))

    @Test func aProjectThreadsControlIsClaimedOncePushedAndKept() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let (sent, user, proposal) = (UUID(), UUID(), UUID())
            try ledger.insert(Self.control(sent, path: h.path), runId: nil)
            try ledger.insert(Self.control(user, path: h.path, role: .user), runId: nil)
            try ledger.insert(ProposalStartTests.proposal(proposal, path: h.path, idea: nil), runId: nil)
            let (recorder, _) = await h.open()
            defer { recorder.stop() }

            #expect(await h.service.claimControl(sent, projectPath: h.path) == .success(Self.claimed))
            #expect(await recorder.waitFor { messages in
                messages.contains { $0.threadValue?.id == sent && $0.threadValue?.started?.sessionId == "s-1" }
            })
            // What a relaunched or other client reads.
            let stored = try #require(try ledger.message(id: sent, projectPath: h.path)?.started)
            #expect(stored.sessionId == "s-1" && stored.dismissed == nil)
            // Once; a user's message, a session proposal, an unknown id and another thread are refused.
            #expect(await h.service.claimControl(sent, projectPath: h.path) == Self.already)
            for id in [user, proposal, UUID()] {
                #expect(await h.service.claimControl(id, projectPath: h.path) == Self.unknown)
            }
            for path in ["/elsewhere", ThreadMessage.globalThread] {
                #expect(await h.service.claimControl(sent, projectPath: path) == Self.unknown)
            }
            // Given back, it can be claimed again, and clients see it unsent.
            await h.service.releaseControl(sent, projectPath: h.path)
            #expect(try ledger.message(id: sent, projectPath: h.path)?.started == nil)
            #expect(await recorder.waitFor { messages in
                messages.last { $0.threadValue?.id == sent }?.threadValue?.started == nil
            })
            #expect(await h.service.claimControl(sent, projectPath: h.path) == .success(Self.claimed))
        }
    }

    @Test func thePanelsControlIsClaimedAndReadBack() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let id = UUID()
            try ledger.insertGlobal(Self.control(id, path: ThreadMessage.globalThread), context: nil, runId: nil)
            let (recorder, _) = await h.openGlobal()
            defer { recorder.stop() }
            #expect(await h.service.claimControl(id, projectPath: ThreadMessage.globalThread) == .success(Self.claimed))
            #expect(await recorder.waitFor { messages in messages.contains { $0.threadValue?.id == id && $0.threadValue?.started != nil } })
            #expect(try await h.service.globalState().first { $0.id == id }?.started?.sessionId == "s-1")
            #expect(await h.service.claimControl(id, projectPath: ThreadMessage.globalThread) == Self.already)
        }
    }

    @Test func storeFailuresAreLogged() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("DROP TABLE supervisor_messages")
            #expect(await h.service.claimControl(UUID(), projectPath: h.path) == .failure(ToolRefusal("store failure")))
            #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: recording a session control failed") })
            try h.store.rawDatabase.execute("DROP TABLE supervisor_proposal_starts")
            await h.service.releaseControl(UUID(), projectPath: h.path)
            #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: releasing a session control failed") })
        }
    }

    @Test func eachControlIsItsOwnRequest() {
        func request(_ control: SessionControl) -> ClientMessage { ClaimedControl(sessionId: "s", control: control).request() }
        #expect(request(.interrupt) == .interrupt(sessionId: "s"))
        #expect(request(.compact(instructions: "k")) == .runCommand(sessionId: "s", command: .compact(instructions: "k")))
        #expect(request(.setModel(model: "opus", effort: nil)) == .setSessionModel(sessionId: "s", model: "opus", effort: nil))
        #expect(request(.stopTask(id: "t1")) == .runCommand(sessionId: "s", command: .stopTask(id: "t1")))
        #expect(request(.resume) == .resumeSession(sessionId: "s"))
        // The client's proof and request id go into the requests that carry them.
        let proof = PresenceProof(signedAt: ProposalStartTests.at, signature: Data([1, 2, 3]))
        let carried = ClaimedControl.Carried(proof: proof, requestId: UUID())
        #expect(ClaimedControl(sessionId: "s", control: .resume).request(carried) == .resumeSession(sessionId: "s", proof: proof))
        #expect(ClaimedControl(sessionId: "s", control: .stopTask(id: "t1")).request(carried)
            == .runCommand(sessionId: "s", command: .stopTask(id: "t1"), proof: proof, requestId: carried.requestId))
        #expect(ClaimedControl(sessionId: "s", control: .compact(instructions: nil)).request(carried)
            == .runCommand(sessionId: "s", command: .compact(instructions: nil), proof: proof, requestId: carried.requestId))
        #expect(ClaimedControl(sessionId: "s", control: .interrupt).request(carried) == .interrupt(sessionId: "s"))
    }

    /// A control whose own request needs presence (a command the host's table asks a proof
    /// for: any command of a session whose agent it cannot tell) needs it through the claim
    /// too: a laptop without a proof is refused and the claim is given back; with the proof
    /// of the control's own statement, the request passes the presence check.
    @Test func aRemoteClaimNeedsTheControlsOwnProof() async throws {
        try await withService { h in
            let harness = try EngineHarness()
            defer { harness.cleanup() }
            try harness.addSession(id: "s-1", status: .idle, agent: .unknown)
            let engine = Self.engine(h, harness)
            let ledger = SupervisorStore(store: h.store)
            let id = UUID()
            try ledger.insert(Self.control(id, path: h.path, .compact(instructions: nil)), runId: nil)
            try Self.session("s-1", in: h.path, harness, agent: .unknown)
            let laptop = LaptopKey()
            let client = ClientOutbox()
            client.setFeatures(ClientFeature.current)
            client.setPresence(.remote(key: laptop.raw))
            let missing = [ServerMessage.error(PresenceGate.Refusal.missing.message)]
            #expect(await engine.handle(.recordProposalControl(messageId: id, projectPath: h.path), client: client) == missing)
            #expect(try ledger.message(id: id, projectPath: h.path)?.started == nil)
            let statement = PresenceStatement.command(sessionId: "s-1", command: .compact(instructions: nil))
            let proof = try laptop.proof(statement, at: harness.clock.now)
            let replies = await engine.handle(.recordProposalControl(messageId: id, projectPath: h.path, proof: proof), client: client)
            let refusals: [PresenceGate.Refusal] = [.notEnrolled, .missing, .stale, .invalid, .replayed]
            #expect(!replies.contains { reply in refusals.contains { reply == .error($0.message) } })
        }
    }

    // MARK: Through the engine

    /// Two clients press the same card at the same moment: exactly one control runs.
    @Test func twoClientsPressingAtOnceRunTheControlOnce() async throws {
        try await withService { h in
            let harness = try EngineHarness()
            defer { harness.cleanup() }
            let engine = Self.engine(h, harness)
            let id = UUID()
            try SupervisorStore(store: h.store).insert(Self.control(id, path: h.path), runId: nil)
            try Self.session("s-1", in: h.path, harness)
            let runs = Mutex<[ClientMessage]>([])
            let perform: @Sendable (ClientMessage) async -> [ServerMessage] = { request in
                runs.withLock { $0.append(request) }
                // Holds the first run open while the other client presses.
                for _ in 0..<20 { await Task.yield() }
                return []
            }
            let path = h.path
            async let first = engine.runProposedControl(id, projectPath: path, client: ClientOutbox(), perform: perform)
            async let second = engine.runProposedControl(id, projectPath: path, client: ClientOutbox(), perform: perform)
            let replies = await [first, second]
            #expect(runs.withLock { $0 } == [.interrupt(sessionId: "s-1")])
            #expect(replies.filter { $0 == [.error(SupervisorService.alreadyControlled)] }.count == 1)
            #expect(replies.filter(\.isEmpty).count == 1)
        }
    }

    /// The claimed control goes through `handle`, with its checks; refused, the claim is given back.
    @Test func aRefusedControlGivesItsClaimBack() async throws {
        try await withService { h in
            let harness = try EngineHarness()
            defer { harness.cleanup() }
            let engine = Self.engine(h, harness)
            let ledger = SupervisorStore(store: h.store)
            let id = UUID()
            try ledger.insert(Self.control(id, path: h.path), runId: nil)
            // No session s-1 in this project: refused at the click (Z3 M5), the claim given back.
            let replies = await engine.handle(.recordProposalControl(messageId: id, projectPath: h.path), client: ClientOutbox())
            #expect(replies == [.error(HostEngine.replyOtherProject)])
            #expect(try ledger.message(id: id, projectPath: h.path)?.started == nil)
            // The session of another project: refused the same way.
            try Self.session("s-1", in: "/elsewhere", harness)
            #expect(await engine.handle(.recordProposalControl(messageId: id, projectPath: h.path), client: ClientOutbox())
                == [.error(HostEngine.replyOtherProject)])
            // In this project, but not running: refused as a client's own interrupt would be.
            try Self.session("s-1", in: h.path, harness)
            #expect(await engine.handle(.recordProposalControl(messageId: id, projectPath: h.path), client: ClientOutbox())
                .contains(where: HostEngine.isRefusal))
            #expect(try ledger.message(id: id, projectPath: h.path)?.started == nil)
            // A claim the supervisor refuses runs nothing.
            #expect(await engine.handle(.recordProposalControl(messageId: UUID(), projectPath: h.path))
                == [.error(SupervisorService.unknownControl)])
            let failure = ServerMessage.failure(HostError(.failed, message: "x"))
            let failed = await engine.runProposedControl(id, projectPath: h.path, client: nil) { _ in [failure] }
            #expect(failed == [failure])
            #expect(try ledger.message(id: id, projectPath: h.path)?.started == nil)
        }
    }

    /// A card in the panel may name a session of any project: it runs through `handle`, with
    /// the control's own checks, and is not refused as another project's.
    @Test func aPanelCardControlsASessionOfAnyProject() async throws {
        try await withService { h in
            let harness = try EngineHarness()
            defer { harness.cleanup() }
            let engine = Self.engine(h, harness)
            let id = UUID()
            try SupervisorStore(store: h.store).insert(Self.control(id, path: ThreadMessage.globalThread), runId: nil)
            try Self.session("s-1", in: h.path, harness)
            let runs = Mutex<[ClientMessage]>([])
            let replies = await engine.runProposedControl(id, projectPath: ThreadMessage.globalThread, client: nil) { request in
                runs.withLock { $0.append(request) }
                return []
            }
            #expect(replies.isEmpty && runs.withLock { $0 } == [.interrupt(sessionId: "s-1")])
            // Through the engine's own message too: the interrupt's checks answer, not the project check.
            let other = UUID()
            try SupervisorStore(store: h.store).insert(Self.control(other, path: ThreadMessage.globalThread), runId: nil)
            let handled = await engine.handle(.recordProposalControl(messageId: other, projectPath: ThreadMessage.globalThread))
            #expect(!handled.contains(.error(HostEngine.replyOtherProject)))
        }
    }

    @Test func withoutASupervisorAndOnTheWire() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.recordProposalControl(messageId: UUID(), projectPath: h.projectPath))
                == [.error("supervisor not available")])
        }
        let id = UUID()
        let message = ClientMessage.recordProposalControl(messageId: id, projectPath: "/p")
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        let subject = message.errorSubject
        #expect(subject.request == RequestName.recordProposalControl && subject.path == "/p" && subject.itemId == id.uuidString)
        #expect(HostFeature.current.contains(.runsProposedControls))
    }
}
