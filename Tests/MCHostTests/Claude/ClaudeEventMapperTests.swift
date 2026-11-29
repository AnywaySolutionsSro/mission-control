import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the mapper tests share: lines written as the CLI writes them, decoded by C1's codec.
enum MapperHarness {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let t1 = t0 + 2
    static let ours = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let alsoOurs = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    static let conversation = "00000000-0000-4000-8000-000000000001"
    static let hostile = #"\u001b[31mred‮txt"#
    static let cleaned = "redtxt"
    static let crashed = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "boom")

    static func mapper() -> ClaudeEventMapper {
        ClaudeEventMapper(sessionId: "s1") { $0 == ours || $0 == alsoOurs }
    }

    /// A mapper inside a turn that began with a `system/init` in `/ws`.
    static func runningMapper() -> ClaudeEventMapper {
        var mapper = mapper()
        _ = mapper.map(initLine(), at: t0)
        return mapper
    }

    static func line(_ json: String) -> ClaudeInbound {
        ClaudeInbound.decode(Data(json.utf8)) ?? .unknown(type: "undecodable")
    }

    static func initLine(
        model: String = "claude-haiku-5-5", cwd: String = "/ws", key: String? = "none", mode: String = "default",
        servers: String = "[]"
    ) -> ClaudeInbound {
        let source = key.map { #","apiKeySource":"\#($0)""# } ?? ""
        return line(
            #"{"type":"system","subtype":"init","session_id":"\#(conversation)","model":"\#(model)","#
                + #""permissionMode":"\#(mode)","cwd":"\#(cwd)","claude_code_version":"2.1.332","#
                + #""mcp_servers":\#(servers)\#(source)}"#)
    }

    static func assistant(_ blocks: String, messageId: String? = "msg_1", uuid: String? = "a-1", parent: String? = nil, error: String? = nil) -> ClaudeInbound {
        let id = messageId.map { #""id":"\#($0)","# } ?? ""
        let own = uuid.map { #","uuid":"\#($0)""# } ?? ""
        let failure = error.map { #","error":"\#($0)""# } ?? ""
        return line(
            #"{"type":"assistant","message":{\#(id)"content":[\#(blocks)]},"parent_tool_use_id":\#(quoted(parent))\#(own)\#(failure)}"#)
    }

    static func toolUse(_ id: String = "toolu_1", name: String = "Bash", input: String = #"{"command":"echo hi"}"#, parent: String? = nil) -> ClaudeInbound {
        assistant(#"{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}"#, parent: parent)
    }

    static func toolResult(_ id: String = "toolu_1", content: String = #""hi""#, isError: Bool = false, structured: String? = nil) -> ClaudeInbound {
        let extra = structured.map { #","tool_use_result":\#($0)"# } ?? ""
        return line(
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":\#(content),"is_error":\#(isError)}]}\#(extra)}"#)
    }

    static func userReplay(_ uuid: UUID = ours, content: String = #""do it""#) -> ClaudeInbound {
        line(#"{"type":"user","message":{"content":\#(content)},"uuid":"\#(uuid.uuidString.lowercased())","isReplay":true}"#)
    }

    static func delta(_ text: String, index: Int? = 0, messageId: String? = "msg_1", type: String = "text_delta", parent: String? = nil) -> ClaudeInbound {
        let member = type == "text_delta" ? "text" : "partial_json"
        let at = index.map { #""index":\#($0),"# } ?? ""
        let id = messageId.map { #","api_message_id":"\#($0)""# } ?? ""
        return line(
            #"{"type":"stream_event","event":{"type":"content_block_delta",\#(at)"delta":{"type":"\#(type)","\#(member)":"\#(text)"}},"parent_tool_use_id":\#(quoted(parent))\#(id)}"#)
    }

    static func result(_ subtype: String = "success", isError: Bool = false, text: String? = "done", cost: String = "0.5") -> ClaudeInbound {
        let body = text.map { #","result":"\#($0)""# } ?? ""
        return line(#"{"type":"result","subtype":"\#(subtype)","is_error":\#(isError),"total_cost_usd":\#(cost)\#(body)}"#)
    }

    static func system(_ subtype: String, _ members: String = "") -> ClaudeInbound {
        line(#"{"type":"system","subtype":"\#(subtype)"\#(members.isEmpty ? "" : "," + members)}"#)
    }

    static func lifecycle(_ uuid: UUID = ours, _ state: String) -> ClaudeInbound {
        .commandLifecycle(uuid: uuid, state: state)
    }

    static func quoted(_ value: String?) -> String {
        value.map { #""\#($0)""# } ?? "null"
    }

    static func toolCalls(_ events: [AgentEvent]) -> [ToolCall] {
        items(events).compactMap { item in
            if case .toolCall(let call) = item.kind { call } else { nil }
        }
    }

    static func items(_ events: [AgentEvent]) -> [TimelineItem] {
        events.compactMap { event in
            if case .item(let item) = event { item } else { nil }
        }
    }

    static func call(
        _ id: String = "toolu_1", name: String = "Bash", summary: String = "echo hi", detail: String? = nil,
        status: ToolCall.Status = .running, durationMs: Int? = nil, filePath: String? = nil, added: Int? = nil,
        removed: Int? = nil, question: QuestionPrompt? = nil, parent: String? = nil, userModified: Bool? = nil
    ) -> AgentEvent {
        .item(TimelineItem(id: id, at: t0, kind: .toolCall(ToolCall(
            toolUseId: id, name: name, summary: summary, detail: detail, status: status, durationMs: durationMs,
            filePath: filePath, linesAdded: added, linesRemoved: removed, question: question, parentToolUseId: parent,
            userModified: userModified))))
    }

    static func plan(_ steps: [PlanStep], at: Date = t0) -> AgentEvent {
        .item(TimelineItem(id: "plan", at: at, kind: .plan(steps)))
    }

    static func ended(_ outcome: TurnEnd.Outcome, byAgent: Bool = false) -> AgentEvent {
        .turnEnded(TurnEnd(outcome: outcome, startedByAgent: byAgent))
    }

    static func metrics(_ cost: Double? = 0.5, model: String? = "claude-haiku-5-5") -> AgentEvent {
        .metrics(SessionMetrics(model: model, contextUsedPercent: nil, costUSD: cost))
    }
}

/// C2: decoded stream-json lines become `AgentEvent`s. Every string is the agent's, so every
/// one is sanitized and bounded here, and every id is checked.
struct ClaudeEventMapperTests {
    typealias H = MapperHarness
    let t0 = H.t0
    let t1 = H.t1

    // MARK: Turns

    @Test func aToolRunsThenSucceeds() throws {
        var mapper = H.mapper()
        let events = try ClaudeFixtures.lines("claude/lines-basic").flatMap { line in
            mapper.map(try #require(ClaudeInbound.decode(line)), at: t0)
        }
        let tool = "toolu_01UFcKH91DrHMTJFjmAy8L2K"
        #expect(H.toolCalls(events).map(\.status) == [.running, .succeeded])
        #expect(H.toolCalls(events).last?.summary == "echo hi")
        #expect(events.last == H.ended(.completed))
        #expect(events == [
            .turnStarted(id: nil),
            .ready(AgentReady(
                conversationId: H.conversation, model: "claude-haiku-5-5", mode: .rules, cliVersion: "2.1.332",
                subscription: nil)),
            .mcp([McpServerInfo(name: "cloudflare", state: .pending, toolCount: nil)]),
            .textDelta(itemId: "msg_011ChW1ZvRmCFaaezRP8toer:t0", text: "started"),
            H.call(tool),
            H.call(tool, detail: "hi", status: .succeeded, durationMs: 0),
            H.metrics(0.007916010000000001),
            H.ended(.completed),
        ])
        #expect(mapper.lastCwd == "/tmp/octopod-fixture/work")
        #expect(!mapper.turnIsRunning)
        #expect(mapper.sessionId == "s1")
    }

    @Test func aTurnThatStartsWithoutAUserMessageIsTheAgents() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.result(), at: t0)
        // A background task ends while the session is idle: the CLI starts a turn by itself.
        #expect(mapper.map(H.system("task_notification", #""task_id":"bk1","status":"completed""#), at: t0).isEmpty)
        #expect(mapper.map(H.initLine(), at: t1) == [.turnStarted(id: nil)])
        #expect(mapper.turnIsRunning)
        #expect(mapper.map(H.result(), at: t1) == [H.metrics(), H.ended(.completed, byAgent: true)])
        // The next turn has no such wake-up: it is the user's again.
        _ = mapper.map(H.initLine(), at: t1)
        #expect(mapper.map(H.result(), at: t1).last == H.ended(.completed))
    }

    @Test func aMessageOfOursMakesTheTurnTheUsers() {
        // Delivered before the turn begins.
        var before = H.runningMapper()
        _ = before.map(H.result(), at: t0)
        _ = before.map(H.system("task_notification", #""task_id":"bk1""#), at: t0)
        _ = before.map(H.lifecycle(H.ours, "started"), at: t0)
        _ = before.map(H.initLine(), at: t0)
        #expect(before.map(H.result(), at: t0).last == H.ended(.completed))

        // Echoed first thing in the turn.
        var first = H.runningMapper()
        _ = first.map(H.result(), at: t0)
        _ = first.map(H.system("task_notification", #""task_id":"bk1""#), at: t0)
        _ = first.map(H.initLine(), at: t0)
        _ = first.map(H.userReplay(), at: t0)
        #expect(first.map(H.result(), at: t0).last == H.ended(.completed))

        // Injected after the agent had begun: the turn stays the agent's.
        var late = H.runningMapper()
        _ = late.map(H.result(), at: t0)
        _ = late.map(H.system("task_notification", #""task_id":"bk1""#), at: t0)
        _ = late.map(H.initLine(), at: t0)
        _ = late.map(H.delta("working"), at: t0)
        _ = late.map(H.userReplay(), at: t0)
        #expect(late.map(H.result(), at: t0).last == H.ended(.completed, byAgent: true))
    }

    @Test func aForegroundTaskEndingMidTurnWakesNothing() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.system("task_notification", #""task_id":"fg1""#), at: t0)
        _ = mapper.map(H.result(), at: t0)
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result(), at: t0).last == H.ended(.completed))
    }

    @Test func laterInitsReportOnlyWhatChanged() {
        let servers = #"[{"name":"cf","status":"connected"},{"name":"gh","status":"needs-auth"},{"name":"x","status":"failed"},"#
            + #"{"name":"y","status":"disabled"},{"name":"z","status":"odd"},{"name":"cf","status":"failed"},{"name":"‮","status":"pending"}]"#
        var mapper = H.mapper()
        let first = mapper.map(H.initLine(mode: "acceptEdits", servers: servers), at: t0)
        #expect(first == [
            .turnStarted(id: nil),
            .ready(AgentReady(
                conversationId: H.conversation, model: "claude-haiku-5-5", mode: .acceptEdits, cliVersion: "2.1.332",
                subscription: nil)),
            .mcp([
                McpServerInfo(name: "cf", state: .connected, toolCount: nil),
                McpServerInfo(name: "gh", state: .needsAuth, toolCount: nil),
                McpServerInfo(name: "x", state: .failed, toolCount: nil),
                McpServerInfo(name: "y", state: .disabled, toolCount: nil),
                McpServerInfo(name: "z", state: .unknown, toolCount: nil),
            ]),
        ])
        // A second init inside the same turn starts no second turn, and nothing changed.
        #expect(mapper.map(H.initLine(servers: servers), at: t0).isEmpty)
        _ = mapper.map(H.result(cost: "1.25"), at: t0)
        // The model changed: the last cost is kept.
        #expect(mapper.map(H.initLine(model: "claude-opus-5-5", servers: "[]"), at: t0) == [
            .turnStarted(id: nil), H.metrics(1.25, model: "claude-opus-5-5"), .mcp([]),
        ])
        // A model name that could not be a launch option is not taken.
        _ = mapper.map(H.result(), at: t0)
        #expect(mapper.map(H.initLine(model: "x; rm -rf ~"), at: t0) == [.turnStarted(id: nil)])
        #expect(mapper.map(H.result(), at: t0) == [H.metrics(0.5, model: "claude-opus-5-5"), H.ended(.completed)])
    }

    @Test func theModeAndTheSubscriptionReachReady() {
        for (wire, mode) in [("plan", PermissionMode.plan), ("bypassPermissions", .bypass), ("auto", .rules)] {
            var mapper = H.mapper()
            mapper.subscription = "Claude \u{1B}[1mUltra"
            let ready = AgentReady(
                conversationId: H.conversation, model: nil, mode: mode, cliVersion: "2.1.332", subscription: "Claude Ultra")
            #expect(mapper.map(H.initLine(model: "bad model", mode: wire), at: t0).contains(.ready(ready)))
        }
    }

    @Test func aVersionThatIsNotOneIsNotPassedOn() {
        var mapper = H.mapper()
        let odd = H.line(#"{"type":"system","subtype":"init","session_id":"\#(H.conversation)","apiKeySource":"none","claude_code_version":"2.1 \u202ebeta"}"#)
        #expect(mapper.map(odd, at: t0).contains(.ready(AgentReady(
            conversationId: H.conversation, model: nil, mode: .rules, cliVersion: nil, subscription: nil))))
    }

    @Test func theWorkingDirectoryMustBeAPlainAbsolutePath() {
        var mapper = H.mapper()
        _ = mapper.map(H.initLine(cwd: "/Users/me/my project"), at: t0)
        #expect(mapper.lastCwd == "/Users/me/my project")
        for bad in ["relative/path", #"/ws‮"#, "/" + String(repeating: "a", count: 1_100), ""] {
            _ = mapper.map(H.initLine(cwd: bad), at: t0)
            #expect(mapper.lastCwd == nil)
        }
        _ = mapper.map(H.line(#"{"type":"system","subtype":"init","session_id":"\#(H.conversation)"}"#), at: t0)
        #expect(mapper.lastCwd == nil)
    }

    @Test func anApiKeySourceIsReportedNotIgnored() {
        var mapper = H.mapper()
        #expect(mapper.map(H.initLine(key: "user"), at: t0).first == .notice(.warning("api-key")))
        #expect(mapper.map(H.initLine(key: nil), at: t0) == [.notice(.warning("api-key"))])
        #expect(!mapper.map(H.initLine(), at: t0).contains(.notice(.warning("api-key"))))
    }

    @Test func turnsEndTheWayTheResultSays() {
        var mapper = H.runningMapper()
        #expect(mapper.map(H.result("error_max_turns", isError: true, text: H.hostile), at: t0)
            == [H.metrics(), H.ended(.failed(.other, H.cleaned))])
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result("error_max_turns", isError: true, text: nil), at: t0).last
            == H.ended(.failed(.other, "error_max_turns")))
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result("success", isError: true, text: "broken"), at: t0).last
            == H.ended(.failed(.other, "broken")))
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result("error_during_execution", isError: true), at: t0).last == H.ended(.interrupted))
        // A result outside a turn ends nothing.
        #expect(mapper.map(H.result(cost: "2"), at: t0) == [H.metrics(2)])
    }

    @Test func authErrorsAskForSignIn() {
        var mapper = H.runningMapper()
        let failed = mapper.map(H.assistant(#"{"type":"text","text":"Please run /login"}"#, error: "authentication_failed"), at: t0)
        #expect(failed.contains(.notice(.authRequired)))
        #expect(mapper.map(H.result("success", isError: true, text: "Please run /login"), at: t0).last
            == H.ended(.failed(.auth, "Please run /login")))

        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.assistant("", error: "oauth_org_not_allowed"), at: t0) == [.notice(.authRequired)])
        // The failure is the turn's: an interrupt-looking result still reads as the failure.
        #expect(mapper.map(H.result("error_during_execution", isError: true, text: nil), at: t0).last
            == H.ended(.failed(.auth, "error_during_execution")))

        #expect(mapper.map(.authStatus(isAuthenticating: true, error: nil), at: t0) == [.notice(.authRequired)])
        #expect(mapper.map(.authStatus(isAuthenticating: false, error: "expired"), at: t0) == [.notice(.authRequired)])
        #expect(mapper.map(.authStatus(isAuthenticating: false, error: nil), at: t0).isEmpty)
    }

    @Test func otherAssistantErrorsFailTheTurnQuietly() {
        var mapper = H.runningMapper()
        #expect(mapper.map(H.assistant("", error: "rate_limit"), at: t0).isEmpty)
        #expect(mapper.map(H.result("success", isError: true, text: "limit"), at: t0).last == H.ended(.failed(.usageLimit, "limit")))
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.assistant("", error: "billing_error"), at: t0).isEmpty)
        #expect(mapper.map(H.result("success", isError: true, text: "bill"), at: t0).last == H.ended(.failed(.other, "bill")))
        // The next turn starts clean.
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result("error_during_execution", isError: true), at: t0).last == H.ended(.interrupted))
    }

    // MARK: Our own messages

    @Test func ourOwnMessagesComeBackOnceWithTheirState() {
        var mapper = H.runningMapper()
        let id = "11111111-1111-4111-8111-111111111111"
        #expect(mapper.map(H.lifecycle(H.ours, "queued"), at: t0) == [.inputState(clientId: H.ours, .queued)])
        #expect(mapper.map(H.lifecycle(H.ours, "started"), at: t0) == [.inputState(clientId: H.ours, .delivered)])
        #expect(mapper.map(H.userReplay(content: #""do \u001b[2Jit\n now""#), at: t1)
            == [.item(TimelineItem(id: id, at: t1, kind: .userMessage(text: "do it\n now")))])
        #expect(mapper.map(H.userReplay(), at: t1).isEmpty)
        // Blocks: the text ones joined, or a placeholder for images alone.
        let blocks = #"[{"type":"text","text":"a"},{"type":"image","source":{}},{"type":"text","text":"b"}]"#
        #expect(H.items(mapper.map(H.userReplay(H.alsoOurs, content: blocks), at: t0)).map(\.kind) == [.userMessage(text: "a\nb")])
    }

    @Test func whatIsNotOursIsNotAUserMessage() {
        var mapper = H.runningMapper()
        let stranger = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        #expect(mapper.map(H.userReplay(stranger), at: t0).isEmpty)
        #expect(mapper.map(H.lifecycle(stranger, "queued"), at: t0).isEmpty)
        #expect(mapper.map(H.lifecycle(H.ours, "paused"), at: t0).isEmpty)
        #expect(mapper.map(H.line(#"{"type":"user","message":{"content":"<task-notification>"}}"#), at: t0).isEmpty)
        #expect(mapper.map(H.line(#"{"type":"user","message":{"content":"x"},"uuid":"not-a-uuid"}"#), at: t0).isEmpty)
        // An image alone is shown as one; an empty message is not shown.
        #expect(H.items(mapper.map(H.userReplay(content: #"[{"type":"image"}]"#), at: t0)).map(\.kind) == [.userMessage(text: "[image]")])
        #expect(mapper.map(H.userReplay(H.alsoOurs, content: #""‮""#), at: t0).isEmpty)
    }

    @Test func anInterruptedTurnDropsWhatWasStillQueued() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.lifecycle(H.ours, "queued"), at: t0)
        _ = mapper.map(H.lifecycle(H.ours, "queued"), at: t0)
        _ = mapper.map(H.lifecycle(H.alsoOurs, "queued"), at: t0)
        _ = mapper.map(H.lifecycle(H.alsoOurs, "started"), at: t0)
        #expect(mapper.map(H.result("error_during_execution", isError: true), at: t0)
            == [.inputState(clientId: H.ours, .dropped), H.metrics(), H.ended(.interrupted)])
        // Dropped once: the next interrupt has nothing queued.
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result("error_during_execution", isError: true), at: t0) == [H.metrics(), H.ended(.interrupted)])
    }

    @Test func aFinishedTurnKeepsWhatIsQueuedForTheNext() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.lifecycle(H.ours, "queued"), at: t0)
        #expect(mapper.map(H.result(), at: t0) == [H.metrics(), H.ended(.completed)])
        #expect(mapper.processEnded(H.crashed, at: t1) == [.inputState(clientId: H.ours, .dropped), .exited(H.crashed)])
    }

    @Test func onlySoManyQueuedMessagesAreRemembered() {
        var seen: [UUID] = []
        let all = (0...ClaudeEventMapper.maxQueuedInputs).map { _ in UUID() }
        var mapper = ClaudeEventMapper(sessionId: "s") { _ in true }
        _ = mapper.map(H.initLine(), at: t0)
        for uuid in all { _ = mapper.map(H.lifecycle(uuid, "queued"), at: t0) }
        for event in mapper.map(H.result("error_during_execution", isError: true), at: t0) {
            if case .inputState(let id, .dropped) = event { seen.append(id) }
        }
        #expect(seen == Array(all.dropFirst()))
    }

    // MARK: The process

    @Test func theProcessEndingClosesEverything() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse(), at: t0)
        _ = mapper.map(H.line(#"{"type":"control_request","request_id":"f1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}"#), at: t0)
        #expect(mapper.processEnded(H.crashed, at: t1) == [
            .approvalCancelled(AgentRequestID(raw: "f1")), H.ended(.interrupted), .exited(H.crashed),
        ])
        #expect(!mapper.turnIsRunning)
        // `exited` is the last event: nothing follows it.
        #expect(mapper.processEnded(H.crashed, at: t1).isEmpty)
        #expect(mapper.map(H.initLine(), at: t1).isEmpty)
    }

    @Test func theProcessEndingClearsBackgroundWorkAndCleansItsLastWords() {
        var mapper = H.mapper()
        _ = mapper.map(H.system("background_tasks_changed", #""tasks":[{"task_id":"bk1","task_type":"local_bash"}]"#), at: t0)
        let noisy = AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "\u{1B}[31mfatal\u{202E}\nline two")
        #expect(mapper.processEnded(noisy, at: t1) == [
            .background([]), .exited(AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "fatal\nline two")),
        ])
    }

    // MARK: Notices

    @Test func backgroundTasksAreALevel() {
        var mapper = H.mapper()
        let two = #""tasks":[{"task_id":"bk1","task_type":"local_bash","description":"gh run \u001b[1mwatch"},"#
            + #"{"task_id":"ag1","task_type":"local_agent","description":"Review"},{"task_id":"bk1","task_type":"local_bash"},"#
            + #"{"task_id":"bad id"},{"task_id":"odd","task_type":"remote"}]"#
        let shell = BackgroundTaskInfo(id: "bk1", kind: .shell, summary: "gh run watch")
        let agent = BackgroundTaskInfo(id: "ag1", kind: .agent, summary: "Review")
        let odd = BackgroundTaskInfo(id: "odd", kind: .unknown, summary: "")
        #expect(mapper.map(H.system("background_tasks_changed", two), at: t0) == [.background([shell, agent, odd])])
        // A task heard ending leaves the level, once.
        #expect(mapper.map(H.system("task_notification", #""task_id":"bk1""#), at: t0) == [.background([agent, odd])])
        #expect(mapper.map(H.system("task_notification", #""task_id":"bk1""#), at: t0).isEmpty)
        #expect(mapper.map(H.system("task_notification"), at: t0).isEmpty)
        #expect(mapper.map(H.system("background_tasks_changed", #""tasks":[]"#), at: t0) == [.background([])])
        #expect(mapper.map(H.system("background_tasks_changed"), at: t0) == [.background([])])
    }

    @Test func onlySoManyBackgroundTasksAreReported() {
        var mapper = H.mapper()
        let tasks = (0..<100).map { #"{"task_id":"t\#($0)"}"# }.joined(separator: ",")
        guard case .background(let level)? = mapper.map(H.system("background_tasks_changed", #""tasks":[\#(tasks)]"#), at: t0).first
        else { Issue.record("no level"); return }
        #expect(level.count == BackgroundTaskInfo.maxTasks)
    }

    @Test func compactionIsANoticeAndARow() {
        var mapper = H.mapper()
        #expect(mapper.map(H.system("status", #""status":"compacting""#), at: t0) == [.notice(.compacting)])
        #expect(mapper.map(H.system("status", #""status":"requesting""#), at: t0).isEmpty)
        let counted = mapper.map(H.system("compact_boundary", #""compact_metadata":{"pre_tokens":49692,"post_tokens":14888}"#), at: t0)
        #expect(counted == [
            .notice(.compacted("49692 → 14888 tokens")),
            .item(TimelineItem(id: "notice:claude:1", at: t0, kind: .notice(text: "Conversation compacted (49692 → 14888 tokens)"))),
        ])
        for metadata in ["", #""compact_metadata":{"pre_tokens":-1,"post_tokens":3}"#, #""compact_metadata":{"pre_tokens":5,"post_tokens":-3}"#, #""compact_metadata":{"pre_tokens":5}"#] {
            let plain = mapper.map(H.system("compact_boundary", metadata), at: t1)
            #expect(plain.first == .notice(.compacted(nil)))
            #expect(H.items(plain).map(\.kind) == [.notice(text: "Conversation compacted")])
        }
        #expect(H.items(mapper.map(H.system("compact_boundary"), at: t1)).map(\.id) == ["notice:claude:6"])
    }

    @Test func aFailedHookIsAQuietNoticeNeverText() {
        var mapper = H.mapper()
        let secret = #""stdout":"TOKEN=abc","stderr":"oops""#
        #expect(mapper.map(H.system("hook_response", #""hook_name":"Pre‮ToolUse:Bash","outcome":"error",\#(secret)"#), at: t0)
            == [.notice(.warning("hook-failed: PreToolUse:Bash"))])
        #expect(mapper.map(H.system("hook_response", #""exit_code":2,\#(secret)"#), at: t0) == [.notice(.warning("hook-failed"))])
        #expect(mapper.map(H.system("hook_response", #""hook_name":"Stop","outcome":"success","exit_code":0"#), at: t0).isEmpty)
        #expect(mapper.map(H.system("hook_started", #""hook_name":"Stop""#), at: t0).isEmpty)
        #expect(mapper.map(H.system("hook_response", #""hook_name":"Stop""#), at: t0).isEmpty)
    }

    @Test func rateLimitEventsBecomeLimits() throws {
        var mapper = H.mapper()
        let week = ClaudeRateLimit(status: "allowed_warning", kind: "seven_day", utilization: 0.44, resetsAt: t0 + 3_600, isUsingOverage: false)
        let hours = ClaudeRateLimit(status: "rejected", kind: "five_hour", utilization: 1, resetsAt: nil, isUsingOverage: false)
        let weekly = try #require(UsageWindow(usedPercent: 44, resetsAt: t0 + 3_600, windowMinutes: 10_080, observedAt: t0))
        let hourly = try #require(UsageWindow(usedPercent: 100, resetsAt: nil, windowMinutes: 300, observedAt: t1))
        #expect(mapper.map(.rateLimit(week), at: t0) == [.limits(AgentLimits(windows: [weekly], rejected: false, observedAt: t0))])
        #expect(mapper.map(.rateLimit(hours), at: t1) == [.limits(AgentLimits(windows: [hourly, weekly], rejected: true, observedAt: t1))])
    }

    @Test func whatTheMapperDoesNotReadAddsNothing() {
        var mapper = H.runningMapper()
        #expect(mapper.map(.unknown(type: "hologram"), at: t0).isEmpty)
        #expect(mapper.map(.controlResponse(id: "req_1", .success(.null)), at: t0).isEmpty)
        #expect(mapper.map(H.system("commands_changed"), at: t0).isEmpty)
        #expect(mapper.map(H.system("task_started", #""task_id":"bk1","is_backgrounded":true"#), at: t0).isEmpty)
    }
}

/// C2: assistant text, streamed deltas, tool calls and their results (`ClaudeEventMapper+Tools`).
struct ClaudeToolMappingTests {
    typealias H = MapperHarness
    let t0 = H.t0
    let t1 = H.t1

    // MARK: Text

    @Test func streamedTextLandsOnTheFinalItem() {
        var mapper = H.runningMapper()
        // Block 0 is thinking: the first text block streams at index 1.
        #expect(mapper.map(H.delta("Hel", index: 1), at: t0) == [.textDelta(itemId: "msg_1:t0", text: "Hel")])
        #expect(mapper.map(H.delta("lo", index: 1), at: t0) == [.textDelta(itemId: "msg_1:t0", text: "lo")])
        #expect(mapper.map(H.delta("Next", index: 3), at: t0) == [.textDelta(itemId: "msg_1:t1", text: "Next")])
        // The CLI then writes each block as its own assistant line of the same message.
        #expect(mapper.map(H.assistant(#"{"type":"thinking","thinking":"hm"}"#, uuid: "a-0"), at: t1).isEmpty)
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"Hello"}"#, uuid: "a-1"), at: t1)
            == [.item(TimelineItem(id: "msg_1:t0", at: t1, kind: .assistantText(text: "Hello")))])
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"Next"}"#, uuid: "a-2"), at: t1)
            == [.item(TimelineItem(id: "msg_1:t1", at: t1, kind: .assistantText(text: "Next")))])
        // Another message counts its own blocks.
        #expect(mapper.map(H.delta("x", messageId: "msg_2"), at: t0) == [.textDelta(itemId: "msg_2:t0", text: "x")])
    }

    @Test func aMessageWithoutAnApiIdIsKeyedByItsLine() {
        var mapper = H.runningMapper()
        let two = #"{"type":"text","text":"one"},{"type":"text","text":"two"}"#
        #expect(H.items(mapper.map(H.assistant(two, messageId: nil, uuid: "line-1"), at: t0)).map(\.id) == ["line-1:t0", "line-1:t1"])
        #expect(mapper.map(H.assistant(two, messageId: nil, uuid: nil), at: t0).isEmpty)
    }

    @Test func textThatCannotBePlacedIsDropped() {
        var mapper = H.runningMapper()
        #expect(mapper.map(H.delta("x", messageId: nil), at: t0).isEmpty)
        #expect(mapper.map(H.delta("x", index: nil), at: t0).isEmpty)
        #expect(mapper.map(H.delta("", index: 0), at: t0).isEmpty)
        // A plan or a tool input streams as JSON, never as the assistant's words.
        #expect(mapper.map(H.delta("{\\\"plan\\\":", type: "input_json_delta"), at: t0).isEmpty)
        #expect(mapper.map(H.line(#"{"type":"stream_event","event":{"type":"message_stop"}}"#), at: t0).isEmpty)
        // An empty block is not an item and is not counted; one that only cleans to nothing is counted.
        #expect(mapper.map(H.assistant(#"{"type":"text","text":""}"#), at: t0).isEmpty)
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"‮"}"#), at: t0).isEmpty)
        #expect(H.items(mapper.map(H.assistant(#"{"type":"text","text":"real"}"#), at: t0)).map(\.id) == ["msg_1:t1"])
    }

    @Test func textIsCleanedAndBounded() {
        var mapper = H.runningMapper()
        let hostile = mapper.map(H.assistant(#"{"type":"text","text":"\#(H.hostile)\r\nnext"}"#), at: t0)
        #expect(H.items(hostile).map(\.kind) == [.assistantText(text: "redtxt\nnext")])
        let long = String(repeating: "a", count: ClaudeEventMapper.maxAssistantTextBytes + 10)
        guard case .assistantText(let text)? = H.items(mapper.map(H.assistant(#"{"type":"text","text":"\#(long)"}"#), at: t0)).first?.kind
        else { Issue.record("no text"); return }
        #expect(text.utf8.count == ClaudeEventMapper.maxAssistantTextBytes)
        // A delta is passed on whole (an escape may span two) but never unbounded.
        let big = String(repeating: "b", count: ClaudeEventMapper.maxDeltaCharacters + 5)
        guard case .textDelta(_, let piece)? = mapper.map(H.delta(big, messageId: "msg_9"), at: t0).first
        else { Issue.record("no delta"); return }
        #expect(piece.count == ClaudeEventMapper.maxDeltaCharacters)
    }

    @Test func onlySoManyStreamedBlocksPerMessageAreFollowed() {
        var mapper = H.runningMapper()
        for index in 0..<ClaudeEventMapper.maxTextBlocks { _ = mapper.map(H.delta("x", index: index), at: t0) }
        #expect(mapper.map(H.delta("x", index: 9_999), at: t0).isEmpty)
        #expect(mapper.map(H.delta("y", index: 3), at: t0) == [.textDelta(itemId: "msg_1:t3", text: "y")])
    }

    // MARK: Tool calls

    @Test func subagentItemsCarryTheirParent() {
        var mapper = H.runningMapper()
        let events = mapper.map(H.toolUse("toolu_2", parent: "toolu_016v"), at: t0)
        #expect(H.toolCalls(events).first?.parentToolUseId == "toolu_016v")
        #expect(events == [H.call("toolu_2", parent: "toolu_016v")])
        #expect(mapper.map(H.toolResult("toolu_2"), at: t1)
            == [H.call("toolu_2", detail: "hi", status: .succeeded, durationMs: 2_000, parent: "toolu_016v")])
        // A subagent's words and task list are not the conversation's.
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"pong"}"#, parent: "toolu_016v"), at: t0).isEmpty)
        #expect(mapper.map(H.delta("po", parent: "toolu_016v"), at: t0).isEmpty)
        let todos = #"{"todos":[{"content":"sub step","status":"pending"}]}"#
        #expect(mapper.map(H.toolUse("toolu_3", name: "TodoWrite", input: todos, parent: "toolu_016v"), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_3"), at: t0).isEmpty)
    }

    @Test func everyStringOfACallIsCleaned() {
        var mapper = H.runningMapper()
        let input = #"{"file_path":"/ws/\#(H.hostile).txt","content":"x"}"#
        let started = mapper.map(H.toolUse(name: "Write", input: input), at: t0)
        #expect(started == [H.call(name: "Write", summary: "/ws/redtxt.txt", filePath: "/ws/redtxt.txt")])
        let finished = mapper.map(H.toolResult(content: #""\#(H.hostile)\nok""#, structured: #"{"type":"create","content":"a\nb\n"}"#), at: t0)
        #expect(finished == [H.call(
            name: "Write", summary: "/ws/redtxt.txt", detail: "redtxt\nok", status: .succeeded, durationMs: 0,
            filePath: "/ws/redtxt.txt", added: 2, removed: 0)])
        // A name is display text too.
        let named = mapper.map(H.toolUse("toolu_4", name: #"mcp__x__‮go"#, input: "{}"), at: t0)
        #expect(named == [H.call("toolu_4", name: "mcp__x__go", summary: "x · go")])
        // No input at all is an empty one.
        let bare = mapper.map(H.assistant(#"{"type":"tool_use","id":"toolu_5","name":"Bash"}"#), at: t0)
        #expect(bare == [H.call("toolu_5", summary: "Bash")])
        // Numbers in an input are read like any other value.
        let timed = mapper.map(H.toolUse("toolu_7", input: #"{"command":"make","timeout":5}"#), at: t0)
        #expect(timed == [H.call("toolu_7", summary: "make")])
    }

    @Test func aResultFillsInTheCall() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse(name: "Edit", input: #"{"file_path":"/ws/a.txt"}"#), at: t0)
        let patch = #"{"structuredPatch":[{"lines":["+a","+b","-c"," d"]}],"userModified":true}"#
        #expect(mapper.map(H.toolResult(content: #"[{"type":"text","text":"edited"}]"#, structured: patch), at: t1) == [H.call(
            name: "Edit", summary: "/ws/a.txt", detail: "edited", status: .succeeded, durationMs: 2_000,
            filePath: "/ws/a.txt", added: 2, removed: 1, userModified: true)])
        // A failure keeps no line counts; a clock that went back gives no negative time.
        _ = mapper.map(H.toolUse("toolu_6", name: "Edit", input: #"{"file_path":"/ws/a.txt"}"#), at: t1)
        #expect(mapper.map(H.toolResult("toolu_6", content: "null", isError: true, structured: patch), at: t0) == [
            .item(TimelineItem(id: "toolu_6", at: t1, kind: .toolCall(ToolCall(
                toolUseId: "toolu_6", name: "Edit", summary: "/ws/a.txt", status: .failed, durationMs: 0,
                filePath: "/ws/a.txt", userModified: true)))),
        ])
        // A result for a call nobody saw, or seen twice, adds nothing.
        #expect(mapper.map(H.toolResult("toolu_404"), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_6"), at: t0).isEmpty)
    }

    @Test func severalResultsInOneLineShareNoStructuredOutput() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse("toolu_a", name: "Write", input: #"{"file_path":"/ws/a"}"#), at: t0)
        _ = mapper.map(H.toolUse("toolu_b", name: "Write", input: #"{"file_path":"/ws/b"}"#), at: t0)
        let both = H.line(
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_a","content":"ok"},"#
                + #"{"type":"tool_result","tool_use_id":"toolu_b","content":"ok"}]},"tool_use_result":{"type":"create","content":"x\n"}}"#)
        let calls = H.toolCalls(mapper.map(both, at: t0))
        #expect(calls.map(\.toolUseId) == ["toolu_a", "toolu_b"])
        #expect(calls.map(\.linesAdded) == [nil, nil])
    }

    @Test func aQuestionCallShowsItsQuestionAndItsAnswer() throws {
        var mapper = H.runningMapper()
        let input = #"{"questions":[{"question":"Which color?","header":"Color","options":[{"label":"red"},{"label":"blue"}]}]}"#
        let asked = try #require(H.toolCalls(mapper.map(H.toolUse(name: "AskUserQuestion", input: input), at: t0)).first)
        #expect(asked.question?.items.map(\.question) == ["Which color?"])
        #expect(asked.question?.answers == nil)
        let answers = #"{"questions":[{"question":"Which color?","options":[{"label":"red"},{"label":"blue"}]}],"answers":{"Which color?":"blue"}}"#
        let answered = try #require(H.toolCalls(mapper.map(H.toolResult(structured: answers), at: t0)).first)
        #expect(answered.question?.answers == [QuestionAnswer(selected: [1])])
        // A skipped question fails, and keeps no answers.
        _ = mapper.map(H.toolUse("toolu_q", name: "AskUserQuestion", input: input), at: t0)
        let skipped = try #require(H.toolCalls(mapper.map(H.toolResult("toolu_q", isError: true, structured: answers), at: t0)).first)
        #expect(skipped.status == .failed)
        #expect(skipped.question?.answers == nil)
    }

    @Test func toolIdsStayInTheirOwnNamespace() {
        var mapper = H.runningMapper()
        // Ids that could replace a message, the plan or a notice are not calls.
        for id in ["plan", "11111111-1111-4111-8111-111111111111", "msg_1:t0", "notice:claude:1"] {
            #expect(mapper.map(H.toolUse(id), at: t0).isEmpty)
            #expect(mapper.map(H.toolResult(id), at: t0).isEmpty)
        }
        #expect(mapper.map(H.toolUse("toolu_ok"), at: t0) == [H.call("toolu_ok")])
    }

    @Test func onlySoManyCallsWaitForAResult() {
        var mapper = H.runningMapper()
        for index in 0...ClaudeEventMapper.maxPendingCalls { _ = mapper.map(H.toolUse("toolu_\(index)"), at: t0) }
        #expect(mapper.map(H.toolResult("toolu_0"), at: t0).isEmpty)
        #expect(H.toolCalls(mapper.map(H.toolResult("toolu_1"), at: t0)).map(\.status) == [.succeeded])
    }

    @Test func aTurnEndingForgetsItsOpenCalls() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse(), at: t0)
        _ = mapper.map(H.result("error_during_execution", isError: true), at: t0)
        #expect(mapper.map(H.toolResult(), at: t0).isEmpty)
    }

    // MARK: The plan

    @Test func aTodoListIsThePlan() {
        var mapper = H.runningMapper()
        let todos = #"{"todos":[{"content":"\#(H.hostile)","status":"completed"},{"content":"Write tests","status":"in_progress","activeForm":"Writing tests"}]}"#
        #expect(mapper.map(H.toolUse(name: "TodoWrite", input: todos), at: t0) == [H.plan([
            PlanStep(title: H.cleaned, state: .done), PlanStep(title: "Writing tests", state: .active),
        ])])
        #expect(mapper.map(H.toolResult(), at: t0).isEmpty)
    }

    @Test func tasksBuildThePlanWhenTheirResultsArrive() {
        var mapper = H.runningMapper()
        #expect(mapper.map(H.toolUse("toolu_c", name: "TaskCreate", input: #"{"subject":"Ship it"}"#), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_c", structured: #"{"task":{"id":"7"}}"#), at: t1)
            == [H.plan([PlanStep(title: "Ship it", state: .pending)], at: t1)])
        #expect(mapper.map(H.toolUse("toolu_u", name: "TaskUpdate", input: #"{"taskId":"7","status":"completed"}"#), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_u"), at: t1) == [H.plan([PlanStep(title: "Ship it", state: .done)], at: t1)])
        // A failed change changes nothing, and reading the list shows nothing.
        _ = mapper.map(H.toolUse("toolu_f", name: "TaskCreate", input: #"{"subject":"Never"}"#), at: t0)
        #expect(mapper.map(H.toolResult("toolu_f", isError: true), at: t0).isEmpty)
        _ = mapper.map(H.toolUse("toolu_g", name: "TaskUpdate", input: #"{"taskId":"7","status":"deleted"}"#), at: t0)
        #expect(mapper.map(H.toolResult("toolu_g", isError: true), at: t0).isEmpty)
        #expect(mapper.map(H.toolUse("toolu_l", name: "TaskList", input: "{}"), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_l"), at: t0).isEmpty)
    }
}
