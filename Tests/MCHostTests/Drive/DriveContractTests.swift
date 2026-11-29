import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F1: the driver contracts are small value types and two protocols. A stub of each
/// protocol fixes the signatures the transport, the drivers and the engine build on.
struct DriveContractTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let uuid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    static let exit = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")
    static let transportSpec = TransportSpec(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "true"], environment: ["PATH": "/bin"],
        workingDirectory: URL(fileURLWithPath: "/tmp"))
    static let launch = AgentLaunchSpec(
        sessionId: "s", agent: .claude, executable: URL(fileURLWithPath: "/bin/sh"),
        workingDirectory: URL(fileURLWithPath: "/tmp"), conversation: .new(id: "c1"), mode: .plan, model: "opus",
        effort: "high", extraDirectories: ["/tmp/extra"], folderTrusted: true, environment: ["PATH": "/bin"])

    // MARK: Failures

    /// Every failure, with text an agent could have written (colour codes, a newline).
    static let hostile = "\u{1B}[31mX\nrm -rf"
    static let failures: [(AgentFailure, String)] = [
        (.notRunning, "The agent is not running."),
        (.launchFailed(hostile), "The agent could not be started."),
        (.handshakeFailed(hostile), "The agent did not complete its handshake."),
        (.timedOut(hostile), "The agent did not answer in time."),
        (.refused(hostile), "The agent refused the request."),
        (.unsupported(hostile), "This agent cannot do that."),
        (.apiKeyInUse, "This session would bill an API key, so it was stopped."),
        (.versionUnsupported(found: hostile, supported: "0.172"),
         "This version of the agent is not supported. Octopod supports 0.172."),
    ]

    @Test func aFailureMessageNeverCarriesAgentText() {
        #expect(AgentFailure.launchFailed("\u{1B}[31mX").message == "The agent could not be started.")
        for (failure, message) in Self.failures {
            #expect(failure.message == message)
            #expect(!failure.message.contains("rm -rf"))
        }
    }

    @Test func theSupportedVersionIsShownAsPlainBoundedText() {
        let message = AgentFailure.versionUnsupported(found: "9", supported: "\u{1B}[31m0.172\n" + String(repeating: "x", count: 500)).message
        #expect(!message.contains("\u{1B}")); #expect(!message.contains("\n"))
        #expect(message.count < 200)
    }

    @Test func failuresCompare() {
        #expect(AgentFailure.refused("a") == .refused("a"))
        #expect(AgentFailure.refused("a") != .refused("b"))
        #expect(TransportFailure.spawnFailed(errno: 2) == .spawnFailed(errno: 2))
        #expect(TransportFailure.notExecutable("/x") != .notRunning)
        #expect(TransportFailure.writeFailed(errno: 32) != .lineTooLong(bytes: 9))
    }

    // MARK: Transport values

    @Test func anExitIsAValue() {
        #expect(Self.exit == AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: ""))
        #expect(Self.exit != AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "boom"))
        #expect(AgentExit.Reason.endOfStream.rawValue == "endOfStream")
        #expect(TransportEvent.exited(Self.exit) != .line(Data("{}".utf8)))
        #expect(TransportEvent.oversizedLine(bytes: 9) == .oversizedLine(bytes: 9))
    }

    @Test func aProcessIdentityIsStoredAsJSON() throws {
        let identity = ProcessIdentity(pid: 41, pgid: 41, startedAt: Self.date)
        let data = try JSONEncoder().encode(identity)
        #expect(try JSONDecoder().decode(ProcessIdentity.self, from: data) == identity)
    }

    @Test func aTransportSpecIsAValue() {
        #expect(Self.transportSpec.arguments == ["-c", "true"])
        #expect(Self.transportSpec == TransportSpec(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "true"], environment: ["PATH": "/bin"],
            workingDirectory: URL(fileURLWithPath: "/tmp")))
    }

    // MARK: Launch

    @Test func aLaunchSpecIsAValue() {
        var copy = Self.launch
        #expect(copy == Self.launch)
        copy = AgentLaunchSpec(
            sessionId: "s", agent: .codex, executable: Self.launch.executable, workingDirectory: Self.launch.workingDirectory,
            conversation: .fork(id: "c1", at: nil), mode: .rules, model: nil, effort: nil, extraDirectories: [],
            folderTrusted: false, environment: [:])
        #expect(copy != Self.launch)
        #expect(AgentLaunchSpec.Conversation.resume(id: "c1") != .new(id: "c1"))
        #expect(Self.launch.mode == .plan); #expect(Self.launch.folderTrusted)
    }

    // MARK: Approvals

    @Test func anApprovalRequestIsAValue() {
        let id = AgentRequestID(raw: "r1")
        let request = ApprovalRequest(
            id: id, kind: .tool(name: "Bash", input: .object(["command": .string("ls")])), toolUseId: "t1", cwd: "/p",
            offersSessionScope: true, alwaysEscalate: false, readable: true)
        #expect(request == ApprovalRequest(
            id: AgentRequestID(raw: "r1"), kind: .tool(name: "Bash", input: .object(["command": .string("ls")])),
            toolUseId: "t1", cwd: "/p", offersSessionScope: true, alwaysEscalate: false, readable: true))
        let kinds: [ApprovalRequest.Kind] = [
            .question(QuestionPrompt(items: []), raw: .null), .question(nil, raw: .null), .plan(text: "# Plan", raw: .null),
            .elicitation(server: "github", message: "Sign in", form: FormPrompt(message: "m", fields: [], url: nil), url: nil),
        ]
        for kind in kinds {
            let other = ApprovalRequest(
                id: id, kind: kind, toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: true, readable: false)
            #expect(other != request); #expect(other.kind == kind)
        }
        #expect(Set([id, AgentRequestID(raw: "r1"), AgentRequestID(raw: "r2")]).count == 2)
    }

    @Test func anAnswerIsAValue() {
        #expect(ApprovalAnswer.allow(scope: .session, switchMode: .acceptEdits) != .allow(scope: .once, switchMode: nil))
        #expect(ApprovalAnswer.deny(message: "no") == .deny(message: "no"))
        #expect(ApprovalAnswer.answers([QuestionAnswer(selected: [0])]) != .skipQuestion)
        #expect(ApprovalAnswer.form(accepted: true, values: ["k": .bool(true)]) != .form(accepted: false, values: [:]))
    }

    // MARK: Events

    @Test func everyEventIsAValue() {
        let ready = AgentReady(conversationId: "c1", model: "opus", mode: .rules, cliVersion: "2.1.332", subscription: "max")
        let catalog = SessionCatalog(sessionId: "s", commands: [], agents: [], models: [], modes: [.rules], mcp: [])
        let item = TimelineItem(id: "i1", at: Self.date, kind: .notice(text: "Interrupted"))
        let request = ApprovalRequest(
            id: AgentRequestID(raw: "r1"), kind: .plan(text: "p", raw: .null), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: true)
        let window = UsageWindow(usedPercent: 44, resetsAt: nil, windowMinutes: 300, observedAt: Self.date)!
        let events: [AgentEvent] = [
            .ready(ready), .catalog(catalog), .turnStarted(id: "t1"), .turnStarted(id: nil),
            .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)),
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: true)),
            .turnEnded(TurnEnd(outcome: .failed(.usageLimit, "limit"), startedByAgent: false)),
            .item(item), .textDelta(itemId: "i1", text: "He"), .approval(request), .approvalCancelled(request.id),
            .inputState(clientId: Self.uuid, .delivered),
            .metrics(SessionMetrics(model: "opus", contextUsedPercent: 12, costUSD: 0.4)),
            .limits(AgentLimits(windows: [window], rejected: true, observedAt: Self.date)),
            .background([BackgroundTaskInfo(id: "b1", kind: .shell, summary: "gh run watch")]),
            .mcp([McpServerInfo(name: "fs", state: .connected, toolCount: 2)]),
            .notice(.authRequired), .notice(.compacting), .notice(.compacted("summary")), .notice(.modelRerouted("sonnet")),
            .notice(.warning("careful")), .notice(.oversizedLine(9_000_000)), .exited(Self.exit),
        ]
        for (index, event) in events.enumerated() {
            #expect(events.firstIndex(of: event) == index)
        }
        #expect(ready.mode == .rules); #expect(ready.subscription == "max")
        #expect(TurnEnd.FailureKind.auth.rawValue == "auth")
        #expect(TurnEnd.FailureKind(rawValue: "context") == .context); #expect(TurnEnd.FailureKind(rawValue: "other") == .other)
    }

    // MARK: Session and runtime

    @Test func sessionInputsAreValues() {
        let mention = Mention(kind: .file, name: "a.swift", path: "a.swift")
        let input = AgentInput(clientId: Self.uuid, text: "hi", mentions: [mention], queueForNextTurn: false)
        #expect(input == AgentInput(clientId: Self.uuid, text: "hi", mentions: [mention], queueForNextTurn: false))
        #expect(input != AgentInput(clientId: Self.uuid, text: "hi", mentions: [], queueForNextTurn: true))
        #expect(SendReceipt.startedTurn != .injected); #expect(SendReceipt.queued == .queued)
        #expect(SessionSettingsChange.model("opus") != .effort("high"))
        #expect(SessionSettingsChange.mode(.plan) != .thinkingTokens(nil))
    }

    @Test func aRuntimeBuildsTransportsAndSessions() async throws {
        let runtime = AgentRuntime(
            makeTransport: { StubTransport(spec: $0) },
            makeSession: { spec, makeTransport in
                spec.agent == .claude ? StubSession(transport: makeTransport(Self.transportSpec)) : nil
            },
            clock: { Self.date })
        #expect(runtime.clock() == Self.date)
        #expect(runtime.makeSession(Self.launch, runtime.makeTransport) != nil)
        let session = try #require(runtime.makeSession(Self.launch, runtime.makeTransport))
        try await session.start()
        #expect(try await session.send(AgentInput(clientId: Self.uuid, text: "hi", mentions: [], queueForNextTurn: false)) == .startedTurn)
        try await session.cancelInput(Self.uuid)
        try await session.interrupt()
        try await session.apply(.mode(.plan))
        #expect(try await session.perform(.status) == .done)
        #expect(try await session.searchFiles("a") == [FileMatch(path: "a", isDirectory: false)])
        #expect(try await session.history().isEmpty)
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(AgentRequestID(raw: "nope"), with: .deny(message: nil))
        }
        #expect(await session.stop() == Self.exit)
        var events: [AgentEvent] = []
        for await event in session.events { events.append(event) }
        #expect(events == [.exited(Self.exit)])
    }

    @Test func aRuntimeWithoutADriverForTheAgentMakesNoSession() {
        var runtime = AgentRuntime(makeTransport: { StubTransport(spec: $0) }, makeSession: { _, _ in nil }, clock: { Self.date })
        #expect(runtime.makeSession(Self.launch, runtime.makeTransport) == nil)
        runtime.clock = { Self.date.addingTimeInterval(1) }
        #expect(runtime.clock() > Self.date)
    }

    @Test func aTransportStartsWritesAndStops() async throws {
        let transport = StubTransport(spec: Self.transportSpec)
        #expect(await transport.identity() == nil)
        let events = try transport.start()
        #expect(await transport.identity() == ProcessIdentity(pid: 7, pgid: 7, startedAt: Self.date))
        try await transport.write(Data("{}".utf8))
        await transport.closeInput()
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Data("{}".utf8)) }
        #expect(await transport.stop(grace: .seconds(1)) == Self.exit)
        var seen: [TransportEvent] = []
        for await event in events { seen.append(event) }
        #expect(seen == [.line(Data("{}".utf8)), .exited(Self.exit)])
        #expect(throws: TransportFailure.notExecutable("/bin/sh")) { try transport.start() }
    }
}

/// Structured sessions (protocol version 3): the engine refuses their messages until it
/// drives sessions through the agents' protocols, and does nothing else with them.
struct StructuredMessagesHostTests {
    @Test func structuredSessionMessagesAreNotServedYet() async throws {
        try await withHarness { h in
            let id = UUID()
            let messages: [ClientMessage] = [
                .runCommand(sessionId: "s-1", command: .compact(instructions: nil)),
                .setSessionMode(sessionId: "s-1", mode: .bypass), .searchFiles(sessionId: "s-1", query: "a", requestId: id),
                .openInTerminal(sessionId: "s-1", interrupt: true), .returnFromTerminal(sessionId: "s-1"),
                .cancelInput(sessionId: "s-1", clientId: id),
            ]
            let before = h.runner.calls
            for message in messages {
                #expect(await h.engine.handle(message) == [.error("not available")])
            }
            #expect(h.runner.calls == before)
        }
    }

    /// A command this host cannot read (a newer client's) is refused as unsupported.
    @Test(arguments: [SessionCommand.unknown, .review(.unknown)])
    func aCommandThisHostCannotReadIsUnsupported(_ command: SessionCommand) async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.runCommand(sessionId: "s-1", command: command)) == [.error("unsupported command")])
        }
    }

    /// A mention of a kind this host does not know is dropped; the message is still sent.
    @Test func aMessageWithAnUnknownMentionIsStillSent() async throws {
        try await withHarness { h in
            let session = try h.addSession()
            let mentions = [Mention(kind: .unknown, name: "x", path: nil)]
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "hello", mentions: mentions)).isEmpty)
            #expect(h.runner.calls.first == ["send-keys", "-t", "=\(session.name):", "-l", "--", "hello"])
        }
    }

    /// The tmux engine has no plan flag for Codex: a plan session asks as the rules do.
    @Test func planModeAsksInTheTmuxEngine() {
        #expect(ClaudeCommand.permissionModeValue(for: .plan) == "plan")
        #expect(CodexCommand.approvalPolicy(for: .plan) == "on-request")
    }

    /// A notice is not part of what the supervisor reads of a session.
    @Test func aNoticeIsNotAnExcerpt() {
        let notice = TimelineItem(id: "n", at: DriveContractTests.date, kind: .notice(text: "Interrupted"))
        #expect(TimelineService.excerpt(notice) == nil)
    }
}

/// The smallest transport: echoes what is written and ends when stopped.
private final class StubTransport: AgentTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let spec: TransportSpec
    private var continuation: AsyncStream<TransportEvent>.Continuation?
    private var started = false
    private var open = false

    init(spec: TransportSpec) {
        self.spec = spec
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { throw .notExecutable(spec.executable.path) }
        let (stream, continuation) = AsyncStream<TransportEvent>.makeStream()
        self.continuation = continuation
        started = true
        open = true
        return stream
    }

    func write(_ line: Data) async throws(TransportFailure) {
        let sink = lock.withLock { open ? continuation : nil }
        guard let sink else { throw .notRunning }
        sink.yield(.line(line))
    }

    func closeInput() async {
        lock.withLock { open = false }
    }

    func stop(grace: Duration) async -> AgentExit {
        let sink = lock.withLock { continuation }
        sink?.yield(.exited(DriveContractTests.exit))
        sink?.finish()
        return DriveContractTests.exit
    }

    func identity() async -> ProcessIdentity? {
        lock.withLock { started } ? ProcessIdentity(pid: 7, pgid: 7, startedAt: DriveContractTests.date) : nil
    }
}

/// The smallest session: an actor, as both drivers are, with a nonisolated event stream.
private actor StubSession: AgentSession {
    nonisolated let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let transport: any AgentTransport

    init(transport: any AgentTransport) {
        self.transport = transport
        (events, continuation) = AsyncStream<AgentEvent>.makeStream()
    }

    func start() async throws(AgentFailure) {
        do {
            _ = try transport.start()
        } catch {
            throw .launchFailed("\(error)")
        }
    }

    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt { .startedTurn }
    func cancelInput(_ clientId: UUID) async throws(AgentFailure) {}
    func interrupt() async throws(AgentFailure) {}
    func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure) {
        throw .refused("unknown request")
    }
    func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {}
    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput { .done }
    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] { [FileMatch(path: query, isDirectory: false)] }
    func history() async throws(AgentFailure) -> [TimelineItem] { [] }

    func stop() async -> AgentExit {
        let exit = await transport.stop(grace: .zero)
        continuation.yield(.exited(exit))
        continuation.finish()
        return exit
    }
}
