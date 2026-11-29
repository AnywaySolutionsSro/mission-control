import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C3: the handshake, turns, messages, settings and the ways a session ends, against scripted
/// `claude` processes. No test runs a real one.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeSessionTests {
    private typealias H = SessionHarness
    private let t0 = MapperHarness.t0

    // MARK: Handshake

    @Test func startHandshakesBeforeAnythingElse() async throws {
        let (session, transport) = H.make("claude/handshake")
        try await session.start()
        #expect(transport.written.count == 1)
        #expect(transport.written.first?["request"]?["subtype"] == "initialize")
        #expect(await H.firstEvent(session) == .ready(H.ready))
    }

    @Test func theCatalogFollowsReadyAndCarriesNoAccountDetails() async throws {
        let (session, _) = H.make("claude/turn")
        try await session.start()
        let events = await H.events(session) { if case .catalog = $0 { true } else { false } }
        let clear = AgentCommandInfo(
            name: "clear", summary: "Start a new session with empty context", argumentHint: "[name]", aliases: ["reset", "new"],
            source: .builtin, route: .passthrough, changesUserConfig: false)
        let skill = AgentCommandInfo(
            name: "example-skill", summary: "An example user skill (user)", argumentHint: nil, aliases: [], source: .custom,
            route: .passthrough, changesUserConfig: false)
        let models = [
            AgentModelOption(id: "default", label: "Default (recommended)", efforts: ["low", "medium", "high"], defaultEffort: nil),
            AgentModelOption(id: "haiku", label: "Haiku", efforts: [], defaultEffort: nil),
        ]
        #expect(events == [
            .ready(H.ready),
            .catalog(SessionCatalog(
                sessionId: "s1", commands: [clear, skill], agents: ["example-agent"], models: models,
                modes: [.rules, .acceptEdits, .plan], mcp: [])),
        ])
        #expect(!String(describing: events).contains("redacted"))
    }

    @Test func theCatalogLeavesOutWhatWouldHaveToBeCleaned() {
        let hostile = #"\u001b[31mred‮"#
        let raw = #"{"commands":[{"name":"ok","description":"\#(hostile) fine"},{"name":"ok"},{"name":"\#(hostile)"},{"name":""}],"#
            + #""agents":[{"name":"a"},{"name":"a"},{"name":"\#(hostile)"}],"#
            + #""models":[{"value":"opus","displayName":"\#(hostile)","supportedEffortLevels":["high","no good"]},{"value":"opus"},{"value":"-x"}]}"#
        let reply = ClaudeInitializeReply.decode(Data(raw.utf8))
        let catalog = reply.map { ClaudeSession.catalog(sessionId: "s1", reply: $0, launched: .bypass) }
        #expect(catalog?.commands.map(\.name) == ["ok"])
        #expect(catalog?.commands.first?.summary == "red fine")
        #expect(catalog?.agents == ["a"])
        #expect(catalog?.models == [AgentModelOption(id: "opus", label: "red", efforts: ["high"], defaultEffort: nil)])
        #expect(catalog?.modes == [.rules, .acceptEdits, .plan, .bypass])
    }

    @Test func aModelWithoutAUsableNameIsShownByItsId() {
        let raw = #"{"commands":[],"agents":[],"models":[{"value":"sonnet"},{"value":"haiku","displayName":"\u001b[0m"}]}"#
        let reply = ClaudeInitializeReply.decode(Data(raw.utf8))
        let catalog = reply.map { ClaudeSession.catalog(sessionId: "s1", reply: $0, launched: .rules) }
        #expect(catalog?.models.map(\.label) == ["sonnet", "haiku"])
    }

    @Test func anApiKeyStopsTheSessionBeforeATurn() async throws {
        let (session, transport) = H.make("claude/api-key")
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
        #expect(transport.stopCalls == 1)
        #expect(!transport.written.contains { $0["type"] == "user" })
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.send(H.input("hi")) }
        #expect(await H.allEvents(session) == [.exited(ScriptedTransport.requestedExit)])
    }

    @Test func aProviderThatIsNotAnthropicIsAnApiKeyToo() async {
        let reply = H.reply.replacingOccurrences(of: "firstParty", with: "bedrock")
        let (session, transport) = H.make(H.script(reply: reply))
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
        #expect(transport.stopCalls == 1)
    }

    @Test func anOldCliIsRefused() async {
        let (session, transport) = H.make("claude/old-version")
        await #expect(throws: AgentFailure.versionUnsupported(found: "2.0.9", supported: "2.1.332 or newer")) {
            try await session.start()
        }
        #expect(transport.stopCalls == 1)
        // Not a failure for good: the session simply is not running.
        await #expect(throws: AgentFailure.notRunning) { try await session.interrupt() }
    }

    @Test func aReplyWithoutAVersionIsRefused() async {
        let (session, _) = H.make(H.script(reply: #"{"account":{"subscriptionType":"Claude Ultra","apiProvider":"firstParty"}}"#))
        await #expect(throws: AgentFailure.versionUnsupported(found: "unknown", supported: "2.1.332 or newer")) {
            try await session.start()
        }
    }

    @Test func aReplyThatIsNotAnObjectFailsTheHandshake() async {
        let (session, transport) = H.make(H.script(reply: #""hello""#))
        await #expect(throws: AgentFailure.handshakeFailed("unreadable reply")) { try await session.start() }
        #expect(transport.stopCalls == 1)
    }

    @Test(arguments: ["bypassPermissions", "auto", "dontAsk"])
    func aModeTheLaunchCouldNotProduceFailsTheHandshake(mode: String) async {
        let reply = H.reply.replacingOccurrences(of: #""default""#, with: #""\#(mode)""#)
        let (session, transport) = H.make(H.script(reply: reply))
        // Bypass that was not launched has a failure of its own: it is one of the two that
        // stop even a process that was already running.
        let expected: AgentFailure = mode == "bypassPermissions" ? .refused("bypass not launched") : .handshakeFailed("unexpected permission mode")
        await #expect(throws: expected) { try await session.start() }
        #expect(ClaudeSession.mustStop(expected) == (mode == "bypassPermissions"))
        #expect(transport.stopCalls == 1)
    }

    @Test func aBypassLaunchReportsBypassAndOffersIt() async throws {
        let reply = H.reply.replacingOccurrences(of: #""default""#, with: #""bypassPermissions""#)
        let (session, transport) = H.make(H.script(reply: reply, [H.expectAny]), spec: H.spec(mode: .bypass))
        try await session.start()
        let events = await H.events(session) { if case .catalog = $0 { true } else { false } }
        #expect(events.first == .ready(AgentReady(
            conversationId: H.sid, model: H.model, mode: .bypass, cliVersion: "2.1.332", subscription: "Claude Ultra")))
        guard case .catalog(let catalog)? = events.last else { Issue.record("no catalog"); return }
        #expect(catalog.modes == [.rules, .acceptEdits, .plan, .bypass])
        let waiting = Task { try await session.apply(.mode(.bypass)) }
        await H.eventually("the mode request") { transport.written.count == 2 }
        #expect(transport.written.last?["request"] == ["subtype": "set_permission_mode", "mode": "bypassPermissions"])
        _ = await session.stop()
        await #expect(throws: AgentFailure.notRunning) { try await waiting.value }
    }

    @Test func aReplyWithoutAModeHasTheLaunchedOne() async throws {
        let reply = #"{"account":{"subscriptionType":"\u001b[31mClaude‮ Ultra","apiProvider":"firstParty"},"claude_code_version":"2.1.400 (Claude Code)"}"#
        let (session, _) = H.make(H.script(reply: reply), spec: H.spec(mode: .plan, model: "no good"))
        try await session.start()
        #expect(await H.firstEvent(session) == .ready(AgentReady(
            conversationId: H.sid, model: nil, mode: .plan, cliVersion: "2.1.400", subscription: "Claude Ultra")))
    }

    @Test func aHandshakeThatGetsNoReplyTimesOutAndStopsTheProcess() async {
        let log = SessionLog()
        let (session, transport) = H.make(H.lines([H.expectAny]), clock: SessionClock(step: 60), log: log)
        await #expect(throws: AgentFailure.handshakeFailed("timed out")) { try await session.start() }
        #expect(transport.stopCalls == 1)
        #expect(log.lines.contains("claude session s1: handshake failed: timed out"))
        #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
    }

    @Test func aProcessThatExitsDuringTheHandshakeFailsIt() async {
        let (session, _) = H.make(H.lines([H.expectInitialize, #"{"exit":1,"stderr":"bad flag"}"#]))
        await #expect(throws: AgentFailure.handshakeFailed("not running")) { try await session.start() }
        #expect(await H.allEvents(session) == [.exited(AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "bad flag"))])
    }

    @Test func aProcessThatCannotBeSpawnedFailsTheLaunch() async {
        let transport = ScriptedTransport(H.script(), startFailure: .spawnFailed(errno: 2))
        let session = H.session(transport)
        await #expect(throws: AgentFailure.launchFailed("spawn")) { try await session.start() }
        #expect(await H.allEvents(session) == [.exited(ClaudeSession.lostExit)])
        await #expect(throws: AgentFailure.refused("already started")) { try await session.start() }
    }

    @Test func anApiKeySeenBeforeTheReplyStopsTheHandshake() async {
        let (session, transport) = H.make(H.lines([H.expectInitialize, H.initLine(key: "ANTHROPIC_API_KEY")]))
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.start() }
        #expect(transport.stopCalls == 1)
    }

    // MARK: The subscription, checked again on every init

    @Test(arguments: ["ANTHROPIC_API_KEY", ""])
    func anInitThatNamesAnApiKeyStopsTheSessionAtOnce(source: String) async throws {
        let log = SessionLog()
        // What the process writes after that init is never shown.
        let script = H.script([H.expectUser, H.initLine(key: source), H.canUseTool("f1")])
        let (session, transport) = H.make(script, log: log)
        try await session.start()
        _ = try await session.send(H.input("hi"))
        let events = await H.allEvents(session)
        #expect(events.last == .exited(ScriptedTransport.requestedExit))
        #expect(!events.contains(where: H.isTurnStart) && H.approvals(events).isEmpty)
        #expect(transport.stopCalls == 1)
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.send(H.input("again")) }
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.answer(AgentRequestID(raw: "f1"), with: .deny(message: nil)) }
        #expect(log.lines.contains("claude session s1: stopped: api key in use"))
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1)
    }

    @Test func anInitWithoutAKeySourceStopsTheSession() async throws {
        let bare = H.send(#"{"type":"system","subtype":"init","session_id":"${SESSION}","permissionMode":"default"}"#)
        let (session, _) = H.make(H.script([H.expectUser, bare]))
        try await session.start()
        _ = try await session.send(H.input("hi"))
        #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
        await #expect(throws: AgentFailure.apiKeyInUse) { try await session.interrupt() }
    }

    @Test func anInitInBypassStopsASessionThatWasNotLaunchedInIt() async throws {
        let (session, transport) = H.make(H.script([H.expectUser, H.initLine(mode: "bypassPermissions")]))
        try await session.start()
        _ = try await session.send(H.input("hi"))
        let events = await H.allEvents(session)
        #expect(!events.contains(where: H.isTurnStart))
        #expect(transport.stopCalls == 1)
        await #expect(throws: AgentFailure.refused("bypass not launched")) { try await session.send(H.input("again")) }
    }

    @Test func theFirstInitMustNameTheLaunchedConversation() async throws {
        let other = "00000000-0000-4000-8000-0000000000ff"
        let (session, transport) = H.make(H.script([H.expectUser, H.initLine(session: other)]))
        try await session.start()
        _ = try await session.send(H.input("hi"))
        #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
        #expect(transport.stopCalls == 1)
        await #expect(throws: AgentFailure.handshakeFailed("conversation mismatch")) { try await session.send(H.input("again")) }
    }

    @Test func aLaterInitMayNameANewConversationAndAnIdIsComparedWithoutCase() async throws {
        let upper = "00000000-0000-4000-8000-00000000ABCD"
        let other = "00000000-0000-4000-8000-0000000000ff"
        let result = H.send(#"{"type":"result","subtype":"success","is_error":false}"#)
        let script = H.script([H.expectUser, H.initLine(session: upper.lowercased()), result, H.initLine(session: other), result])
        let (session, transport) = H.make(script, spec: H.spec(conversation: .resume(id: upper)))
        try await session.start()
        _ = try await session.send(H.input("hi"))
        var ends = 0
        let events = await H.events(session) { event in
            if H.isTurnEnd(event) { ends += 1 }
            return ends == 2
        }
        #expect(events.filter(H.isTurnStart).count == 2)
        #expect(transport.stopCalls == 0)
        #expect(try await session.send(H.input("more", id: H.second)) == .startedTurn)
    }

    @Test func aForkIsReadyOnlyWhenItsFirstInitNamesTheNewConversation() async throws {
        let forked = "00000000-0000-4000-8000-0000000000f0"
        let script = H.script([H.expectUser, H.initLine(session: forked)])
        let (session, _) = H.make(script, spec: H.spec(conversation: .fork(id: H.sid, at: nil)))
        try await session.start()
        _ = try await session.send(H.input("hi"))
        let events = await H.events(session) { if case .ready = $0 { true } else { false } }
        guard case .catalog? = events.first else { Issue.record("the catalog comes first"); return }
        #expect(events.dropFirst() == [
            .turnStarted(id: nil),
            .ready(AgentReady(conversationId: forked, model: H.model, mode: .rules, cliVersion: "2.1.332", subscription: "Claude Ultra")),
        ])
    }

    // MARK: Turns and messages

    @Test func aTurnStreamsFromTheMessageToItsResult() async throws {
        let (session, transport) = H.make("claude/turn")
        try await session.start()
        #expect(try await session.send(H.input("Reply with the word hi")) == .startedTurn)
        let events = await H.events(session, until: H.isTurnEnd)
        let id = H.first.uuidString.lowercased()
        #expect(transport.written.last == [
            "type": "user", "uuid": .string(id), "parent_tool_use_id": .null,
            "message": ["role": "user", "content": "Reply with the word hi"],
        ])
        #expect(events.dropFirst(2) == [
            .inputState(clientId: H.first, .queued), .inputState(clientId: H.first, .delivered),
            .turnStarted(id: nil), .mcp([]),
            .item(TimelineItem(id: id, at: t0, kind: .userMessage(text: "Reply with the word hi"))),
            .textDelta(itemId: "msg_01:t0", text: "h"), .textDelta(itemId: "msg_01:t0", text: "i"),
            .item(TimelineItem(id: "msg_01:t0", at: t0, kind: .assistantText(text: "hi"))),
            .metrics(SessionMetrics(model: H.model, contextUsedPercent: nil, costUSD: 0.01)),
            .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)),
        ])
        #expect(transport.unmetExpectations.isEmpty)
        // The turn is over: the next message starts one.
        #expect(try await session.send(H.input("more", id: H.second)) == .startedTurn)
    }

    @Test func sendingWhileWorkingInjects() async throws {
        let (session, transport) = H.make("claude/inject")
        try await session.start()
        #expect(try await session.send(H.input("first")) == .startedTurn)
        #expect(try await session.send(H.input("also this", id: H.second)) == .injected)
        #expect(transport.unmetExpectations.isEmpty)
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(events.contains(.inputState(clientId: H.second, .delivered)))
        #expect(events.filter(H.isTurnStart).count == 1)
    }

    @Test func aMessageSentDuringARunningTurnInjectsToo() async throws {
        let (session, _) = H.make("claude/inject")
        try await session.start()
        _ = try await session.send(H.input("first"))
        _ = await H.events(session, until: H.isTurnStart)
        #expect(try await session.send(H.input("also this", id: H.second)) == .injected)
    }

    @Test func aMessageThatCannotBeSentIsRefused() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        await #expect(throws: AgentFailure.refused("message size")) { try await session.send(H.input("")) }
        let huge = String(repeating: "é", count: ClaudeSession.maxInputBytes / 2 + 1)
        await #expect(throws: AgentFailure.refused("message size")) { try await session.send(H.input(huge)) }
        await #expect(throws: AgentFailure.unsupported("queue for the next turn")) {
            try await session.send(H.input("later", queue: true))
        }
        #expect(transport.written.count == 1)
    }

    @Test func aLineTheTransportCannotCarryIsRefusedAndTheNextMessageStillStartsATurn() async throws {
        let log = SessionLog()
        let transport = RefusingTransport(H.script([H.expectUser])) { line in
            line["message"]?["content"] == "too long" ? .lineTooLong(bytes: 9) : nil
        }
        let session = H.session(transport, log: log)
        try await session.start()
        await #expect(throws: AgentFailure.refused("line too long")) { try await session.send(H.input("too long")) }
        // Not sent: the id is not one of this session's messages.
        #expect(await !session.sent.contains(H.first))
        #expect(try await session.send(H.input("fits", id: H.second)) == .startedTurn)
        #expect(log.lines.contains("claude session s1: write failed: user"))
        #expect(transport.inner.unmetExpectations.isEmpty)
    }

    @Test func cancellingAMessageDropsItOnlyWhenTheCliSaysSo() async throws {
        let cancelled = #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"${c}","response":{"cancelled":true}}}}"#
        let kept = #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"${c}","response":{}}}}"#
        let expectCancel = #"{"expect":{"type":"control_request","request":{"subtype":"cancel_async_message","message_uuid":"${u1}"}},"capture":{"c":"request_id"}}"#
        let (session, transport) = H.make(H.script([H.expectUser, expectCancel, cancelled, expectCancel, kept]))
        try await session.start()
        await #expect(throws: AgentFailure.refused("unknown message")) { try await session.cancelInput(H.first) }
        _ = try await session.send(H.input("hi"))
        try await session.cancelInput(H.first)
        await #expect(throws: AgentFailure.refused("not cancelled")) { try await session.cancelInput(H.first) }
        #expect(transport.unmetExpectations.isEmpty)
        _ = await session.stop()
        #expect(await H.allEvents(session).filter { $0 == .inputState(clientId: H.first, .dropped) }.count == 1)
    }

    @Test func onlyTheLatestMessagesAreRemembered() {
        let sent = ClaudeSentMessages()
        let ids = (0...ClaudeSentMessages.limit).map { _ in UUID() }
        for id in ids { #expect(sent.insert(id)) }
        #expect(!sent.insert(ids[5]))
        sent.remove(ids[7])
        sent.remove(ids[7])
        #expect(!sent.contains(ids[7]))
        #expect(!sent.contains(ids[0]))
        #expect(sent.contains(ids[1]) && sent.contains(ids[5]) && sent.contains(ids[ClaudeSentMessages.limit]))
    }

    // MARK: Interrupt and settings

    @Test func interruptEndsTheTurnAndCancelsOpenPrompts() async throws {
        let (session, transport) = H.make("claude/interrupt")
        try await session.start()
        _ = try await session.send(H.input("run it"))
        _ = await H.events(session, until: H.isApproval)
        try await session.interrupt()
        let events = await H.events(session, until: H.isTurnEnd)
        let cancelled = try #require(events.firstIndex(of: .approvalCancelled(AgentRequestID(raw: "c1"))))
        let ended = try #require(events.firstIndex(of: .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))))
        #expect(cancelled < ended)
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(AgentRequestID(raw: "c1"), with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func modeModelAndEffortAreControlRequests() async throws {
        func expect(_ subtype: String) -> [String] {
            [
                #"{"expect":{"type":"control_request","request":{"subtype":"\#(subtype)"}},"capture":{"r":"request_id"}}"#,
                #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"${r}","response":{}}}}"#,
            ]
        }
        let steps = ["set_permission_mode", "set_model", "apply_flag_settings", "set_max_thinking_tokens", "set_max_thinking_tokens"]
        let (session, transport) = H.make(H.script(steps.flatMap(expect)))
        try await session.start()
        try await session.apply(.mode(.plan))
        try await session.apply(.model("opus[1m]"))
        try await session.apply(.effort("xhigh"))
        try await session.apply(.thinkingTokens(4_000))
        try await session.apply(.thinkingTokens(nil))
        #expect(transport.written.dropFirst().map { $0["request"] } == [
            ["subtype": "set_permission_mode", "mode": "plan"], ["subtype": "set_model", "model": "opus[1m]"],
            ["subtype": "apply_flag_settings", "settings": ["effortLevel": "xhigh"]],
            ["subtype": "set_max_thinking_tokens", "max_thinking_tokens": 4_000],
            ["subtype": "set_max_thinking_tokens", "max_thinking_tokens": .null],
        ])
        #expect(Set(transport.written.compactMap { $0["request_id"]?.stringValue }).count == 6)
        await #expect(throws: AgentFailure.unsupported("restart required")) { try await session.apply(.mode(.bypass)) }
        await #expect(throws: AgentFailure.refused("unsafe model")) { try await session.apply(.model("--dangerously-skip-permissions")) }
        await #expect(throws: AgentFailure.refused("unsafe effort")) { try await session.apply(.effort("a b")) }
        await #expect(throws: AgentFailure.refused("thinking tokens")) { try await session.apply(.thinkingTokens(-1)) }
        await #expect(throws: AgentFailure.refused("thinking tokens")) { try await session.apply(.thinkingTokens(.max)) }
        #expect(transport.written.count == 6)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aRefusedRequestThrowsTheCliCodeAndNeverItsText() async throws {
        let refusal = #"{"send":{"type":"control_response","response":{"subtype":"error","request_id":"${r}","error":"Cannot set it: secret text","error_code":"bypass_not_launched"}}}"#
        let bare = #"{"send":{"type":"control_response","response":{"subtype":"error","request_id":"${r}","error":"secret text"}}}"#
        let expect = #"{"expectAny":true,"capture":{"r":"request_id"}}"#
        let log = SessionLog()
        let (session, _) = H.make(H.script([expect, refusal, expect, bare]), log: log)
        try await session.start()
        await #expect(throws: AgentFailure.refused("bypass_not_launched")) { try await session.apply(.mode(.plan)) }
        await #expect(throws: AgentFailure.refused("error")) { try await session.apply(.mode(.plan)) }
        #expect(!log.lines.joined().contains("secret"))
    }

    @Test func commandsSearchAndHistoryAreNotOfferedYet() async throws {
        let (session, _) = H.make(H.script())
        await #expect(throws: AgentFailure.unsupported("commands")) { _ = try await session.perform(.context) }
        await #expect(throws: AgentFailure.unsupported("file search")) { _ = try await session.searchFiles("a") }
        await #expect(throws: AgentFailure.unsupported("history")) { _ = try await session.history() }
    }

    // MARK: The environment

    @Test func anInheritedApiKeyNeverReachesTheChild() throws {
        let environment = [
            "ANTHROPIC_API_KEY": "k", "OPENAI_API_KEY": "k", "CODEX_API_KEY": "k", "ANTHROPIC_BASE_URL": "u", "CLAUDECODE": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli", "MC_SOCKET": "s", "CODEX_HOME": "/tmp/octopod-scripted/codex",
            "CLAUDE_CONFIG_DIR": "/tmp/octopod-scripted/config", "PATH": "/usr/bin", "LANG": "en_US.UTF-8",
        ]
        let made = SessionLog()
        let spec = H.spec(mode: .bypass, environment: environment)
        _ = try ClaudeSession.make(spec: spec, makeTransport: { transportSpec in
            HomeGuard.assertIsolated(transportSpec)
            made.add(transportSpec.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            made.add(transportSpec.arguments.joined(separator: " "))
            return ScriptedTransport(H.script())
        }, clock: { MapperHarness.t0 }, log: { _ in })
        #expect(made.lines.first == "CLAUDE_CONFIG_DIR=/tmp/octopod-scripted/config LANG=en_US.UTF-8 PATH=/usr/bin")
        let arguments = try #require(made.lines.last)
        #expect(arguments.hasSuffix("--permission-mode bypassPermissions --session-id \(H.sid) --model \(H.model)"))
        for banned in ["--dangerously", "--bare", "--setting-sources", "--strict-mcp-config", "--disable-slash-commands"] {
            #expect(!arguments.contains(banned))
        }
    }

    @Test func aSessionIsNotMadeForAnUnsafeSpec() {
        #expect(throws: AgentFailure.launchFailed("unsafe model: --x")) {
            _ = try ClaudeSession.make(
                spec: H.spec(model: "--x"), makeTransport: { _ in ScriptedTransport(H.script()) }, clock: { MapperHarness.t0 },
                log: { _ in })
        }
    }

    @Test func aFailureIsLoggedAsAWordNeverAsItsText() {
        let codes = [
            AgentFailure.notRunning, .launchFailed("secret"), .handshakeFailed("step"), .timedOut("secret"), .refused("code"),
            .unsupported("secret"), .apiKeyInUse, .versionUnsupported(found: "secret", supported: "secret"),
        ].map(ClaudeSession.code)
        #expect(codes == [
            "not running", "launch failed", "step", "timed out", "code", "unsupported", "api key in use", "version unsupported",
        ])
    }
}
