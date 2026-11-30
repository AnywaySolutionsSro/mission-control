import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the command tests share: one control round trip of a script, and specs with a
/// folder and a home of the test's own.
enum CommandHarness {
    private typealias H = SessionHarness

    static func expect(_ subtype: String, as name: String = "rq") -> String {
        #"{"expect":{"type":"control_request","request":{"subtype":"\#(subtype)"}},"capture":{"\#(name)":"request_id"}}"#
    }

    static func answer(_ body: String, to name: String = "rq") -> String {
        H.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"${\#(name)}","response":\#(body)}}"#)
    }

    /// A started session over a script that answers one `subtype` request with `body`.
    static func answering(_ subtype: String, with body: String, log: SessionLog = SessionLog()) async throws -> (ClaudeSession, ScriptedTransport) {
        let made = H.make(H.script([expect(subtype), answer(body)]), log: log)
        try await made.0.start()
        return made
    }

    static func spec(in scratch: ScratchHome, conversation: AgentLaunchSpec.Conversation = .new(id: H.sid), home: Bool = true) -> AgentLaunchSpec {
        AgentLaunchSpec(
            sessionId: "s1", agent: .claude, executable: URL(fileURLWithPath: "/tmp/octopod-scripted/bin/claude"),
            workingDirectory: URL(fileURLWithPath: scratch.project), conversation: conversation, mode: .rules, model: H.model,
            effort: nil, extraDirectories: [], folderTrusted: true, environment: home ? ["HOME": scratch.home] : [:])
    }

    static func catalogs(_ events: [AgentEvent]) -> [SessionCatalog] {
        events.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }
    }

    static func request(_ line: JSONValue?) -> JSONValue? { line?["request"] }
}

/// C4: native commands against scripted `claude` processes: typed commands, MCP, the panels,
/// and what is refused. No test runs a real one.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeCommandsTests {
    private typealias H = SessionHarness
    private typealias C = CommandHarness
    private let message = SessionHarness.first.uuidString.lowercased()

    // MARK: Compact and clear

    @Test func compactIsSentAsTheUsersText() async throws {
        let (session, transport) = H.make("claude/compact")
        try await session.start()
        #expect(try await session.perform(.compact(instructions: "keep the API")) == .done)
        let line = try #require(transport.written.last)
        #expect(line["type"] == "user")
        #expect(line["message"] == ["role": "user", "content": "/compact keep the API"])
        // Not a message of the conversation: its id is not kept, and no row shows it.
        let id = try #require(line["uuid"]?.stringValue.flatMap(UUID.init(uuidString:)))
        #expect(await !session.sent.contains(id))
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(events.contains(.notice(.compacting)))
        #expect(events.contains(.notice(.compacted("49099 → 3120 tokens"))))
        #expect(!events.contains { if case .item(let item) = $0, case .userMessage = item.kind { true } else { false } })
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func anArgumentIsCheckedAndTrimmed() async throws {
        let (session, transport) = H.make(H.script([H.expectUser]))
        try await session.start()
        // Too long, or nothing left once hidden characters are gone.
        for hostile in ["\u{202E}\u{200B}", String(repeating: "x", count: ClaudeSession.maxInstructionBytes + 1), String(repeating: "x", count: 1 << 20)] {
            await #expect(throws: AgentFailure.refused("argument")) { _ = try await session.perform(.compact(instructions: hostile)) }
        }
        #expect(transport.written.count == 1)
        #expect(try await session.perform(.compact(instructions: "  \n ")) == .done)
        #expect(transport.written.last?["message"]?["content"] == "/compact")
    }

    @Test func instructionsMayHaveSeveralLinesAndLoseWhatIsHidden() async throws {
        let (session, transport) = H.make(H.script([H.expectUser]))
        try await session.start()
        #expect(try await session.perform(.compact(instructions: "keep the API\r\nand the \u{1B}[31mtests\u{202E}\n")) == .done)
        #expect(transport.written.last?["message"]?["content"] == "/compact keep the API\nand the tests")
    }

    @Test func aTypedCommandWaitsForTheTurnToEnd() async throws {
        let (session, transport) = H.make(H.script([H.expectUser, H.initLine()]))
        try await session.start()
        _ = try await session.send(H.input("work"))
        await #expect(throws: AgentFailure.refused("turn running")) { _ = try await session.perform(.compact(instructions: nil)) }
        await #expect(throws: AgentFailure.refused("turn running")) { _ = try await session.perform(.newConversation) }
        #expect(transport.written.count == 2)
    }

    @Test func aTypedCommandThatWasNotWrittenLeavesNoTurnAwaited() async throws {
        let transport = RefusingTransport(H.script([H.expectUser])) { line in
            line["message"]?["content"] == "/clear" ? .lineTooLong(bytes: 9) : nil
        }
        let session = H.session(transport)
        try await session.start()
        await #expect(throws: AgentFailure.refused("line too long")) { _ = try await session.perform(.newConversation) }
        // And no clear was written: the first init must still name the launched conversation.
        #expect(await !session.wroteClear)
        await #expect(throws: AgentFailure.refused("line too long")) { _ = try await session.send(H.input("/clear")) }
        #expect(await !session.wroteClear)
        #expect(try await session.send(H.input("hi", id: H.second)) == .startedTurn)
        // And one that was written begins a turn: the next message joins it.
        let (other, _) = H.make(H.script([H.expectUser, H.expectUser]))
        try await other.start()
        _ = try await other.perform(.newConversation)
        #expect(try await other.send(H.input("hi")) == .injected)
    }

    @Test func clearBeginsANewConversation() async throws {
        let fresh = "00000000-0000-4000-8000-0000000000c2"
        let (session, transport) = H.make("claude/clear")
        try await session.start()
        #expect(try await session.perform(.newConversation) == .done)
        #expect(transport.written.last?["message"]?["content"] == "/clear")
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(events.dropFirst(2).prefix(3) == [
            .turnStarted(id: nil),
            .ready(AgentReady(conversationId: fresh, model: H.model, mode: .rules, cliVersion: "2.1.332", subscription: "Claude Ultra")),
            .item(TimelineItem(id: "notice:claude:conversation:\(fresh)", at: MapperHarness.t0, kind: .notice(text: "New conversation"))),
        ])
        #expect(await session.mapper.conversation == fresh)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aClearTypedAsAMessageMayNameANewConversationToo() async throws {
        let fresh = "00000000-0000-4000-8000-0000000000c2"
        // The aliases are the ones the CLI lists for its own `clear`, not a user command's.
        let listed = H.reply.replacingOccurrences(
            of: #""commands":[]"#,
            with: #""commands":[{"name":"clear","builtin":true,"aliases":["reset","new"]},{"name":"wipe","aliases":["zap"]}]"#)
        for text in ["/clear", "  /reset now", "/new\tname"] {
            let (session, _) = H.make(H.script(reply: listed, [H.expectUser, H.initLine(session: fresh)]))
            try await session.start()
            _ = try await session.send(H.input(text))
            #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
            #expect(await session.mapper.conversation == fresh)
        }
        // Any other first message, and the first init must name the launched conversation.
        for text in ["clear", "please /clear", "/clearly", "/compact", "/zap", "/wipe", "/", " "] {
            let (session, transport) = H.make(H.script(reply: listed, [H.expectUser, H.initLine(session: fresh)]))
            try await session.start()
            _ = try await session.send(H.input(text))
            await H.eventually("the stop") { transport.stopCalls == 1 }
            await #expect(throws: AgentFailure.handshakeFailed("conversation mismatch")) { _ = try await session.send(H.input("more", id: H.second)) }
        }
        // Without a listing only `/clear` itself is known.
        let (bare, transport) = H.make(H.script([H.expectUser, H.initLine(session: fresh)]))
        try await bare.start()
        _ = try await bare.send(H.input("/reset"))
        await H.eventually("the stop") { transport.stopCalls == 1 }
    }

    @Test func aClearTakenIntoARunningTurnLiftsNothing() async throws {
        let fresh = "00000000-0000-4000-8000-0000000000c2"
        let (session, transport) = H.make(H.script([H.expectUser, H.expectUser, H.initLine(session: fresh)]))
        try await session.start()
        #expect(try await session.send(H.input("work")) == .startedTurn)
        // It does not start the turn, so the turn's init is not its answer.
        #expect(try await session.send(H.input("/clear", id: H.second)) == .injected)
        await H.eventually("the stop") { transport.stopCalls == 1 }
        #expect(await !session.wroteClear)
    }

    // MARK: Commands typed as a message

    @Test func aCommandThatNeedsThePaletteIsNotSentAsText() async throws {
        let (session, transport) = H.make(H.script([H.expectUser, H.expectUser, H.expectUser]))
        try await session.start()
        for text in ["/login", "/mcp disable example-server", "  /rewind", "/add-dir /tmp/extra", "/reload-plugins", "/reload-skills",
                     "/permissions", "/color red", "/plugin install x", "/statusline\nnow"] {
            let name = String(text.split(whereSeparator: \.isWhitespace)[0])
            await #expect(throws: AgentFailure.refused("Use the command palette for \(name)")) { _ = try await session.send(H.input(text)) }
        }
        // Nothing was written, and the id is not one of this session's messages.
        #expect(transport.written.count == 1)
        #expect(await !session.sent.contains(H.first))
        // The user's own text and the commands that are sent as typed still go.
        #expect(try await session.send(H.input("/compact keep the API")) == .startedTurn)
        #expect(try await session.send(H.input("do not /login for me", id: H.second)) == .injected)
        #expect(try await session.send(H.input("/loginx", id: UUID())) == .injected)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func anAliasOfSuchACommandIsNotSentAsTextEither() async throws {
        let listed = H.reply.replacingOccurrences(
            of: #""commands":[]"#,
            with: #""commands":[{"name":"login","builtin":true,"aliases":["signin"]},{"name":"deploy","aliases":["ship"]},{"name":"mcp","aliases":["servers"]}]"#)
        let (session, transport) = H.make(H.script(reply: listed, [H.expectUser, H.expectUser]))
        try await session.start()
        // The refusal names the built-in, not what was typed.
        await #expect(throws: AgentFailure.refused("Use the command palette for /login")) { _ = try await session.send(H.input("/signin now")) }
        // Z3 M-7: in any case, an alias or a name: the CLI may resolve it either way.
        for text in ["/SignIn now", "/LOGIN", "/Mcp disable x"] {
            let name = text.lowercased().contains("mcp") ? "mcp" : "login"
            await #expect(throws: AgentFailure.refused("Use the command palette for /\(name)"), "\(text)") {
                _ = try await session.send(H.input(text))
            }
        }
        #expect(transport.written.count == 1)
        // An alias of the user's own command, and one of an entry that is no built-in, still go.
        #expect(try await session.send(H.input("/ship it")) == .startedTurn)
        #expect(try await session.send(H.input("/servers", id: H.second)) == .injected)
    }

    @Test func onlyAnotherConversationIsReadyAgain() {
        var mapper = MapperHarness.mapper()
        let first = mapper.map(MapperHarness.initLine(), at: MapperHarness.t0)
        #expect(first.contains { if case .ready = $0 { true } else { false } })
        _ = mapper.map(MapperHarness.result(), at: MapperHarness.t0)
        // The same conversation, however it is written: a turn, nothing more.
        let upper = MapperHarness.line(
            #"{"type":"system","subtype":"init","session_id":"\#(MapperHarness.conversation.uppercased())","model":"claude-haiku-5-5","apiKeySource":"none","mcp_servers":[]}"#)
        #expect(mapper.map(upper, at: MapperHarness.t0) == [.turnStarted(id: nil)])
        _ = mapper.map(MapperHarness.result(), at: MapperHarness.t0)
        // Another one that names no model keeps the model the session had.
        let other = "00000000-0000-4000-8000-0000000000c3"
        let moved = MapperHarness.line(#"{"type":"system","subtype":"init","session_id":"\#(other)","apiKeySource":"none","mcp_servers":[]}"#)
        #expect(mapper.map(moved, at: MapperHarness.t1) == [
            .turnStarted(id: nil),
            .ready(AgentReady(conversationId: other, model: "claude-haiku-5-5", mode: .rules, cliVersion: nil, subscription: nil)),
            .item(TimelineItem(id: "notice:claude:conversation:\(other)", at: MapperHarness.t1, kind: .notice(text: "New conversation"))),
            // The new conversation's context is empty; the cost is the process's.
            MapperHarness.metrics(0.5, context: 0),
        ])
        #expect(mapper.conversation == other)
    }

    // MARK: MCP

    @Test func mcpListMapsStates() async throws {
        let (session, transport) = H.make("claude/mcp")
        try await session.start()
        let servers = [
            McpServerInfo(name: "example-server", state: .needsAuth, toolCount: nil),
            McpServerInfo(name: "example-tools", state: .connected, toolCount: 61),
            McpServerInfo(name: "example-off", state: .disabled, toolCount: 4),
        ]
        #expect(try await session.perform(.mcpList) == .mcp(servers))
        #expect(try await session.perform(.mcpReconnect(server: "example-server")) == .done)
        #expect(try await session.perform(.mcpToggle(server: "example-off", enabled: true)) == .done)
        #expect(C.request(transport.written.last) == ["subtype": "mcp_toggle", "serverName": "example-off", "enabled": true])
        #expect(transport.unmetExpectations.isEmpty)
        _ = await session.stop()
        // The list is an event too, for every client.
        #expect(await H.allEvents(session).contains(.mcp(servers)))
    }

    @Test func aServerMustBeOneTheCliListed() async throws {
        let initial = H.send(
            #"{"type":"system","subtype":"init","session_id":"${SESSION}","mcp_servers":[{"name":"from-init","status":"pending"}],"permissionMode":"default","apiKeySource":"none"}"#)
        let script = H.script([H.expectUser, initial, C.expect("mcp_reconnect"), C.answer("{}")])
        let (session, transport) = H.make(script)
        try await session.start()
        // Nothing is listed yet.
        await #expect(throws: AgentFailure.refused("unknown server")) { _ = try await session.perform(.mcpReconnect(server: "from-init")) }
        _ = try await session.send(H.input("hi"))
        #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
        await #expect(throws: AgentFailure.refused("unknown server")) { _ = try await session.perform(.mcpToggle(server: "made-up", enabled: false)) }
        #expect(transport.written.count == 2)
        #expect(try await session.perform(.mcpReconnect(server: "from-init")) == .done)
    }

    @Test func aServerListThatCannotBeReadChangesNothing() async throws {
        let log = SessionLog()
        let good = #"{"mcpServers":[{"name":"example-server","status":"connected"}]}"#
        let script = H.script([
            C.expect("mcp_status"), C.answer(good), C.expect("mcp_status", as: "r2"), C.answer(#"{"mcpServers":null}"#, to: "r2"),
            C.expect("mcp_reconnect", as: "r3"), C.answer("{}", to: "r3"),
        ])
        let (session, _) = H.make(script, log: log)
        try await session.start()
        let listed = [McpServerInfo(name: "example-server", state: .connected, toolCount: nil)]
        #expect(try await session.perform(.mcpList) == .mcp(listed))
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await session.perform(.mcpList) }
        // The list from before stands: its server can still be named.
        #expect(await session.servers == listed)
        #expect(try await session.perform(.mcpReconnect(server: "example-server")) == .done)
        _ = await session.stop()
        #expect(await H.allEvents(session).filter { if case .mcp = $0 { true } else { false } } == [.mcp(listed)])
        #expect(log.lines.last?.contains("unreadable-answer=1") == true)
    }

    @Test func aServerNameIsCheckedBeforeItIsSent() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        for name in ["", "a\u{1B}[31m", "a\u{202E}b", "two\nlines", String(repeating: "n", count: 200), String(repeating: "n", count: 1 << 20)] {
            await #expect(throws: AgentFailure.refused("server name")) { _ = try await session.perform(.mcpReconnect(server: name)) }
            await #expect(throws: AgentFailure.refused("server name")) { _ = try await session.perform(.mcpToggle(server: name, enabled: false)) }
        }
        #expect(transport.written.count == 1)
    }

    // MARK: Panels

    @Test func contextIsATableAndTheSessionsContextShare() async throws {
        let (session, transport) = H.make("claude/context")
        try await session.start()
        #expect(try await session.perform(.context) == .table(title: "Context", rows: [
            ["Total", "49099 of 1000000 tokens"], ["System prompt", "3100"], ["Messages", "45999"], ["Free space", "950901"],
        ]))
        #expect(transport.unmetExpectations.isEmpty)
        _ = await session.stop()
        #expect(await H.allEvents(session).contains(.metrics(SessionMetrics(model: H.model, contextUsedPercent: 4.9, costUSD: nil))))
    }

    @Test func theMeasuredShareOutlivesATurnThatReportsNone() async throws {
        // `get_context_usage` gave the share; the turn's `result` carries a cost and no usage.
        let script = H.script([C.expect("get_context_usage"), C.answer(#"{"percentage":12.5,"categories":[]}"#), H.expectUser, H.initLine(),
                               H.send(#"{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.25}"#)])
        let (session, _) = H.make(script)
        try await session.start()
        #expect(try await session.perform(.context) == .table(title: "Context", rows: []))
        _ = try await session.send(H.input("hi"))
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(events.contains(.metrics(SessionMetrics(model: H.model, contextUsedPercent: 12.5, costUSD: nil))))
        #expect(events.contains(.metrics(SessionMetrics(model: H.model, contextUsedPercent: 12.5, costUSD: 0.25))))
    }

    @Test func memoryFilesComeFromTheContextUsage() async throws {
        let (session, _) = try await C.answering("get_context_usage", with: #"{"memoryFiles":[{"path":"/tmp/octopod-scripted/CLAUDE.md","type":"Project","tokens":812}]}"#)
        #expect(try await session.perform(.memoryFiles) == .table(title: "Memory files", rows: [["/tmp/octopod-scripted/CLAUDE.md", "Project", "812"]]))
        _ = await session.stop()
        // An answer without a share reports none.
        #expect(await !H.allEvents(session).contains { if case .metrics = $0 { true } else { false } })
    }

    @Test func usageAndStatusAreTables() async throws {
        let (session, transport) = H.make("claude/usage")
        try await session.start()
        #expect(try await session.perform(.usage) == .table(title: "Usage", rows: [
            ["Cost (list price)", "$0.42"], ["Lines", "+12 −3"], ["Plan", "max"],
            ["5-hour limit", "37% used, resets 2027-01-01T05:00:00Z"], ["7-day limit", "12% used"],
        ]))
        // The settings themselves never leave the driver.
        #expect(try await session.perform(.status) == .table(title: "Status", rows: [["Model", "claude-opus-5-5"], ["Effort", "high"]]))
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func rulesHooksAndTasksAskTheirOwnRequest() async throws {
        let rules = try await C.answering("list_permission_rules", with: #"{"rules":[{"behavior":"allow","rule":"Bash(npm test)","source":"session"}]}"#)
        #expect(try await rules.0.perform(.permissionRules) == .table(title: "Permission rules", rows: [["allow", "Bash(npm test)", "session", ""]]))
        let hooks = try await C.answering("get_hooks_listing", with: #"{"hooks":[{"event":"Stop","matcher":"","type":"command","displayText":"say done","sourceLabel":"User settings"}]}"#)
        #expect(try await hooks.0.perform(.hooks) == .table(title: "Hooks", rows: [["Stop", "", "command", "say done", "User settings"]]))
        let output = try await C.answering("get_task_output", with: #"{"output":"built\n","total_bytes":6,"truncated":false}"#)
        #expect(try await output.0.perform(.taskOutput(id: "task-1")) == .text("built"))
        #expect(C.request(output.1.written.last) == ["subtype": "get_task_output", "task_id": "task-1"])
        let stop = try await C.answering("stop_task", with: "{}")
        #expect(try await stop.0.perform(.stopTask(id: "task-1")) == .done)
        #expect(C.request(stop.1.written.last) == ["subtype": "stop_task", "task_id": "task-1"])
        let skills = try await C.answering("reload_skills", with: #"{"skills":[]}"#)
        #expect(try await skills.0.perform(.reloadSkills) == .done)
        for bad in ["", "a b", "../x", "id\u{1B}", String(repeating: "t", count: 129)] {
            await #expect(throws: AgentFailure.refused("task id")) { _ = try await stop.0.perform(.stopTask(id: bad)) }
            await #expect(throws: AgentFailure.refused("task id")) { _ = try await stop.0.perform(.taskOutput(id: bad)) }
        }
        #expect(stop.1.written.count == 2)
    }

    @Test func anAnswerThatCannotBeReadIsNotAnEmptyPanel() async throws {
        let panels: [(String, SessionCommand)] = [
            ("get_context_usage", .context), ("get_context_usage", .memoryFiles), ("get_usage", .usage), ("get_settings", .status),
            ("list_permission_rules", .permissionRules), ("get_hooks_listing", .hooks), ("get_task_output", .taskOutput(id: "task-1")),
        ]
        for (subtype, command) in panels {
            let log = SessionLog()
            let (session, _) = try await C.answering(subtype, with: #"{"error":"not here"}"#, log: log)
            await #expect(throws: AgentFailure.refused("unreadable answer"), "\(command.name)") { _ = try await session.perform(command) }
            _ = await session.stop()
            #expect(log.lines.last?.contains("unreadable-answer=1") == true)
        }
    }

    @Test func aCommandClaudeCannotDoSaysSo() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        await #expect(throws: AgentFailure.unsupported("queueList")) { _ = try await session.perform(.queueList) }
        let none: [SessionCommand] = [
            .review(.uncommitted), .rewindConversation(itemId: message), .fork(itemId: nil), .mcpLogin(server: "example-server"),
            .addDirectory(path: "/tmp/extra"), .export, .goal("ship it"), .memoryMode(true), .queueDelete(id: "q"), .cleanBackground, .unknown,
        ]
        for command in none {
            await #expect(throws: AgentFailure.unsupported(command.name.rawValue)) { _ = try await session.perform(command) }
        }
        // Nothing was sent for any of them.
        #expect(transport.written.count == 1)
    }

    @Test func aSessionThatIsNotRunningRunsNothing() async {
        let (session, transport) = H.make(H.script())
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.perform(.context) }
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.searchFiles("a") }
        #expect(transport.written.isEmpty)
    }

    @Test func aCommandTheCliDoesNotAnswerTimesOut() async throws {
        let clock = SessionClock()
        let (session, transport) = H.make(H.script([H.expectAny]), clock: clock, timeout: .milliseconds(50))
        try await session.start()
        let waiting = Task { await H.failure { _ = try await session.perform(.mcpList) } }
        await H.eventually("the request") { transport.written.count == 2 }
        clock.advance(by: 0.06)
        #expect(await waiting.value == .timedOut("mcp_status"))
        // The session goes on.
        await #expect(throws: AgentFailure.unsupported("export")) { _ = try await session.perform(.export) }
    }

    @Test func aCommandTheCliRefusesIsRefusedByItsCodeOnly() async throws {
        let log = SessionLog()
        let refusal = H.send(#"{"type":"control_response","response":{"subtype":"error","request_id":"${rq}","error":"secret text","error_code":"reload_plugins_busy"}}"#)
        let (session, _) = H.make(H.script([C.expect("reload_plugins"), refusal]), log: log)
        try await session.start()
        await #expect(throws: AgentFailure.refused("reload_plugins_busy")) { _ = try await session.perform(.reloadPlugins) }
        #expect(!log.lines.joined().contains("secret"))
    }

}
