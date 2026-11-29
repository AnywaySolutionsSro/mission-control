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

/// C4: native commands, the `@` picker's search, the command list when it changes, images and
/// history, against scripted `claude` processes. No test runs a real one.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeCommandsTests {
    private typealias H = SessionHarness
    private typealias C = CommandHarness
    private let message = SessionHarness.first.uuidString.lowercased()

    // MARK: File search

    @Test func fileSearchAsksTheCli() async throws {
        let (session, transport) = H.make("claude/file-suggestions")
        try await session.start()
        #expect(try await session.searchFiles("Host") == [
            FileMatch(path: "Sources/MCHost", isDirectory: true),
            FileMatch(path: "Sources/MCHost/Engine/HostEngine.swift", isDirectory: false),
        ])
        #expect(C.request(transport.written.last) == ["subtype": "file_suggestions", "query": "Host"])
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aQueryIsCheckedBeforeItIsSent() async throws {
        let (session, transport) = try await C.answering("file_suggestions", with: #"{"suggestions":[{"path":"a.txt"}]}"#)
        for query in ["a\u{1B}[31m", "a\nb", "a\u{202E}b", String(repeating: "q", count: ClaudeSession.maxQueryBytes + 1), String(repeating: "é", count: 200)] {
            await #expect(throws: AgentFailure.refused("query")) { _ = try await session.searchFiles(query) }
        }
        #expect(transport.written.count == 1)
        // The picker opens with nothing typed yet.
        #expect(try await session.searchFiles("") == [FileMatch(path: "a.txt", isDirectory: false)])
    }

    @Test func matchesOfAnotherFolderAreNotShown() async throws {
        let elsewhere = #"{"suggestions":[{"path":"a.txt"}],"cwd":"/tmp/octopod-elsewhere"}"#
        let moved = H.send(
            #"{"type":"system","subtype":"init","cwd":"/tmp/octopod-elsewhere","session_id":"${SESSION}","mcp_servers":[],"permissionMode":"default","apiKeySource":"none"}"#)
        let script = H.script([C.expect("file_suggestions"), C.answer(elsewhere), H.expectUser, moved, C.expect("file_suggestions", as: "r2"), C.answer(elsewhere, to: "r2")])
        let (session, _) = H.make(script)
        try await session.start()
        #expect(try await session.searchFiles("a").isEmpty)
        // Once the process says it works there, the paths are this session's.
        _ = try await session.send(H.input("hi"))
        #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
        #expect(try await session.searchFiles("a") == [FileMatch(path: "a.txt", isDirectory: false)])
    }

    // MARK: Rewind

    @Test func rewindPreviewsBeforeItRewinds() async throws {
        let (session, transport) = H.make("claude/rewind")
        try await session.start()
        // Nothing was previewed: nothing is rewound, and nothing is asked.
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        #expect(transport.written.count == 1)
        #expect(try await session.perform(.rewindFiles(itemId: message, dryRun: true)) == .rewindPreview(files: ["a.txt"], added: 0, removed: 3))
        #expect(C.request(transport.written.last) == ["subtype": "rewind_files", "user_message_id": .string(message), "dry_run": true])
        #expect(try await session.perform(.rewindFiles(itemId: message.uppercased(), dryRun: false)) == .done)
        #expect(C.request(transport.written.last)?["dry_run"] == false)
        // One preview allows one rewind.
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        #expect(transport.written.count == 3)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aPreviewAllowsOnlyItsOwnMessage() async throws {
        let other = H.second.uuidString.lowercased()
        let (session, transport) = try await C.answering("rewind_files", with: #"{"canRewind":true,"filesChanged":["a.txt"]}"#)
        _ = try await session.perform(.rewindFiles(itemId: message, dryRun: true))
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: other, dryRun: false)) }
        for id in ["u1", "", "../../x", "-rf", message + "0", "not-a-uuid-not-a-uuid-not-a-uuid-123"] {
            await #expect(throws: AgentFailure.refused("not a message")) { _ = try await session.perform(.rewindFiles(itemId: id, dryRun: true)) }
        }
        #expect(transport.written.count == 2)
    }

    @Test func aRewindTheCliCannotDoIsRefused() async throws {
        for body in [#"{"canRewind":false,"error":"No file checkpoint found"}"#, "{}", "null"] {
            let (session, _) = try await C.answering("rewind_files", with: body)
            await #expect(throws: AgentFailure.refused("cannot rewind")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: true)) }
            // A preview that failed allows nothing.
            await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        }
    }

    @Test func aTurnSinceThePreviewVoidsIt() async throws {
        let preview = #"{"canRewind":true,"filesChanged":["a.txt"]}"#
        let script = H.script([
            C.expect("rewind_files"), C.answer(preview), H.expectUser, H.initLine(), C.expect("rewind_files", as: "r2"), C.answer(preview, to: "r2"),
        ])
        let (session, transport) = H.make(script)
        try await session.start()
        _ = try await session.perform(.rewindFiles(itemId: message, dryRun: true))
        _ = try await session.send(H.input("change a file", id: H.second))
        #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
        // The turn may have changed what the preview described.
        await #expect(throws: AgentFailure.refused("preview first")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        // A preview is allowed while the turn runs; the rewind is not.
        _ = try await session.perform(.rewindFiles(itemId: message, dryRun: true))
        await #expect(throws: AgentFailure.refused("turn running")) { _ = try await session.perform(.rewindFiles(itemId: message, dryRun: false)) }
        #expect(transport.written.count == 4)
    }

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
        for hostile in ["keep\u{1B}[31m this", "keep\u{202E}this", "two\nlines", String(repeating: "x", count: ClaudeSession.maxInstructionLength + 1),
                        String(repeating: "x", count: 1 << 20)] {
            await #expect(throws: AgentFailure.refused("argument")) { _ = try await session.perform(.compact(instructions: hostile)) }
        }
        #expect(transport.written.count == 1)
        #expect(try await session.perform(.compact(instructions: "  \n ")) == .done)
        #expect(transport.written.last?["message"]?["content"] == "/compact")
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
        #expect(try await session.send(H.input("hi")) == .startedTurn)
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
            .item(TimelineItem(id: "notice:claude:1", at: MapperHarness.t0, kind: .notice(text: "New conversation"))),
        ])
        #expect(await session.mapper.conversation == fresh)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aClearTypedAsAMessageMayNameANewConversationToo() async throws {
        let fresh = "00000000-0000-4000-8000-0000000000c2"
        for text in ["/clear", "  /reset now", "/new\tname"] {
            let (session, _) = H.make(H.script([H.expectUser, H.initLine(session: fresh)]))
            try await session.start()
            _ = try await session.send(H.input(text))
            #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
            #expect(await session.mapper.conversation == fresh)
        }
        #expect(!ClaudeSession.isClear(""))
        #expect(!ClaudeSession.isClear(" \n "))
        // Any other first message, and the first init must name the launched conversation.
        for text in ["clear", "please /clear", "/clearly", "/compact"] {
            let (session, transport) = H.make(H.script([H.expectUser, H.initLine(session: fresh)]))
            try await session.start()
            _ = try await session.send(H.input(text))
            await H.eventually("the stop") { transport.stopCalls == 1 }
            await #expect(throws: AgentFailure.handshakeFailed("conversation mismatch")) { _ = try await session.send(H.input("more", id: H.second)) }
        }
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
            .item(TimelineItem(id: "notice:claude:1", at: MapperHarness.t1, kind: .notice(text: "New conversation"))),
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

    @Test func aServerNameIsCheckedBeforeItIsSent() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        for name in ["", "a\u{1B}[31m", "a\u{202E}b", "two\nlines", String(repeating: "n", count: 200)] {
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
        let script = H.script([C.expect("get_context_usage"), C.answer(#"{"percentage":12.5}"#), H.expectUser, H.initLine(),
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

    // MARK: The command list

    @Test func aChangedCommandListIsANewCatalog() async throws {
        let (session, _) = H.make("claude/catalog")
        try await session.start()
        _ = await session.stop()
        let catalogs = C.catalogs(await H.allEvents(session))
        #expect(catalogs.count == 2)
        #expect(catalogs.first?.commands.contains { $0.name == "example-plugin:found-later" } == false)
        let found = catalogs.last?.commands.first { $0.name == "example-plugin:found-later" }
        #expect(found?.source == .skill)
        #expect(found?.route == .passthrough)
        // What the list did not carry stays as it was.
        #expect(catalogs.last?.agents == ["example-agent"])
        #expect(catalogs.last?.commands.first { $0.name == "login" }?.route == catalogs.first?.commands.first { $0.name == "login" }?.route)
    }

    @Test func aListThatChangesNothingOrCannotBeReadIsNoCatalog() async throws {
        let log = SessionLog()
        let lines = [
            #"{"type":"system","subtype":"commands_changed","commands":[]}"#, #"{"type":"system","subtype":"commands_changed","commands":"all of them"}"#,
            #"{"type":"system","subtype":"commands_changed"}"#,
        ]
        let (session, _) = H.make(H.script(lines.map(H.send)), log: log)
        try await session.start()
        _ = await session.stop()
        #expect(C.catalogs(await H.allEvents(session)).count == 1)
    }

    @Test func aListBeforeTheHandshakeChangesNothing() async throws {
        let log = SessionLog()
        let transport = HandTransport()
        let session = H.session(transport, log: log)
        let starting = Task { try await session.start() }
        await H.eventually("initialize") { transport.written.count == 1 }
        let id = transport.written.first?["request_id"]?.stringValue ?? ""
        transport.send(#"{"type":"system","subtype":"commands_changed","commands":[{"name":"early"}]}"#)
        transport.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(H.reply)}}"#)
        try await starting.value
        _ = await session.stop()
        let catalogs = C.catalogs(await H.allEvents(session))
        #expect(catalogs.count == 1)
        #expect(catalogs.first?.commands.contains { $0.name == "early" } == false)
        #expect(log.lines.last?.contains("relisted-unread=1") == true)
    }

    @Test func reloadingPluginsListsTheCommandsAndAgentsAgain() async throws {
        let body = #"{"commands":[{"name":"fresh","description":"A new one"}],"agents":[{"name":"helper"}],"plugins":[],"mcpServers":[],"error_count":0}"#
        let (session, _) = try await C.answering("reload_plugins", with: body)
        #expect(try await session.perform(.reloadPlugins) == .done)
        _ = await session.stop()
        let catalogs = C.catalogs(await H.allEvents(session))
        #expect(catalogs.count == 2)
        #expect(catalogs.last?.commands.first?.name == "fresh")
        #expect(catalogs.last?.agents == ["helper"])
        // An answer that lists nothing readable changes nothing.
        let log = SessionLog()
        let (other, _) = try await C.answering("reload_plugins", with: "null", log: log)
        #expect(try await other.perform(.reloadPlugins) == .done)
        _ = await other.stop()
        #expect(C.catalogs(await H.allEvents(other)).count == 1)
        #expect(log.lines.last?.contains("relisted-unread=1") == true)
    }

    // MARK: Images

    @Test func anImageTheMessageNamesIsAttached() async throws {
        let scratch = try ScratchHome()
        try ClaudeAttachmentsTests.png.write(to: URL(fileURLWithPath: scratch.project + "/shot.png"))
        let (session, transport) = H.make(H.script([H.expectUser]), spec: C.spec(in: scratch))
        try await session.start()
        let input = AgentInput(clientId: H.first, text: "what is this?", mentions: [ClaudeAttachmentsTests.image("shot.png")], queueForNextTurn: false)
        #expect(try await session.send(input) == .startedTurn)
        #expect(transport.written.last?["message"]?["content"] == [
            ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": .string(ClaudeAttachmentsTests.png.base64EncodedString())]],
            ["type": "text", "text": "what is this?"],
        ])
    }

    @Test func anImageThatMayNotBeAttachedRefusesTheMessage() async throws {
        let scratch = try ScratchHome()
        try Data("not an image".utf8).write(to: URL(fileURLWithPath: scratch.project + "/notes.png"))
        let (session, transport) = H.make(H.script([H.expectUser]), spec: C.spec(in: scratch))
        try await session.start()
        func input(_ path: String, id: UUID) -> AgentInput {
            AgentInput(clientId: id, text: "look", mentions: [ClaudeAttachmentsTests.image(path)], queueForNextTurn: false)
        }
        await #expect(throws: AgentFailure.refused("image type")) { _ = try await session.send(input("notes.png", id: H.first)) }
        await #expect(throws: AgentFailure.refused("image path")) { _ = try await session.send(input("../../etc/hosts", id: H.first)) }
        // Nothing was sent, and the id is not one of this session's messages.
        #expect(transport.written.count == 1)
        #expect(await !session.sent.contains(H.first))
        #expect(try await session.send(H.input("without it", id: H.second)) == .startedTurn)
    }

    // MARK: History

    @Test func historyIsTheLaunchedConversationsTranscript() async throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        let expected = TranscriptFixtures.timeline(try TranscriptFixtures.items("tools"))
        // Read without the process: a session that was never started, or has ended.
        let (session, transport) = H.make(H.script(), spec: C.spec(in: scratch, conversation: .resume(id: ScratchHome.conversation)))
        #expect(try await session.history() == expected)
        #expect(transport.written.isEmpty)
        // A fork shows its source up to the point it forks at.
        let at = try #require(expected.dropFirst().first?.id)
        let (fork, _) = H.make(H.script(), spec: C.spec(in: scratch, conversation: .fork(id: ScratchHome.conversation, at: at)))
        #expect(try await fork.history() == Array(expected.prefix(2)))
        let (whole, _) = H.make(H.script(), spec: C.spec(in: scratch, conversation: .fork(id: ScratchHome.conversation, at: nil)))
        #expect(try await whole.history() == expected)
    }

    @Test func historyFollowsTheConversationTheProcessNames() async throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        try scratch.write("normal", as: "00000000-0000-4000-8000-0000000000c2")
        let (session, _) = H.make("claude/clear", spec: C.spec(in: scratch))
        try await session.start()
        _ = try await session.perform(.newConversation)
        #expect(await H.events(session, until: H.isTurnEnd).last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(try await session.history() == TranscriptFixtures.timeline(try TranscriptFixtures.items("normal")))
    }

    @Test func withoutAHomeThereIsNoHistory() async throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        let (session, _) = H.make(H.script(), spec: C.spec(in: scratch, home: false))
        await #expect(throws: AgentFailure.unsupported("history")) { _ = try await session.history() }
        // A conversation with no transcript has an empty history.
        let (other, _) = H.make(H.script(), spec: C.spec(in: scratch, conversation: .new(id: "00000000-0000-4000-8000-000000000009")))
        #expect(try await other.history().isEmpty)
    }
}
