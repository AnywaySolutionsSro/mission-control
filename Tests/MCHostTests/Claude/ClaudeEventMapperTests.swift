import Foundation
import MCProtocol
import Testing
@testable import MCHost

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
        let tool = "toolu_000000000000000000000001"
        #expect(H.toolCalls(events).map(\.status) == [.running, .succeeded])
        #expect(H.toolCalls(events).last?.summary == "echo hi")
        #expect(events.last == H.ended(.completed))
        #expect(events == [
            .turnStarted(id: nil),
            .ready(AgentReady(
                conversationId: H.conversation, model: "claude-haiku-5-5", mode: .rules, cliVersion: "2.1.332",
                subscription: nil)),
            .mcp([McpServerInfo(name: "example-server", state: .pending, toolCount: nil)]),
            .textDelta(itemId: "msg_000000000000000000000001:t0", text: "started"),
            H.call(tool),
            H.call(tool, detail: "hi", status: .succeeded, durationMs: 0),
            // The last request's tokens over the model's window.
            H.metrics(0.007916010000000001, context: 49_614.0 / 1_000_000 * 100),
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

    @Test func aNotificationThatNamesNoTaskWakesNothing() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.result(), at: t0)
        _ = mapper.map(H.system("task_notification"), at: t0)
        _ = mapper.map(H.system("task_notification", #""task_id":"bad id""#), at: t0)
        _ = mapper.map(H.initLine(), at: t0)
        #expect(mapper.map(H.result(), at: t0).last == H.ended(.completed))
    }

    /// An id the API or the CLI made: 20 or more letters and digits that are not all zeros.
    static let recordedId = #"\b(toolu|msg|req)_(?!0{20})[A-Za-z0-9]{20,}"#

    @Test func theRecordedLinesNameNoPersonalData() throws {
        // Every file under the folder, at any depth. The scripts have their own scan
        // (`AgentScriptTests.fixturesNameNoPersonalData`).
        let folder = ClaudeFixtures.url("claude")
        let names = (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? [])
            .filter { !$0.hasSuffix(".agentscript") && !folder.appendingPathComponent($0).hasDirectoryPath }
        #expect(names.count >= 6)
        for name in names {
            // The malformed lines hold bytes that are not UTF-8, on purpose.
            let text = String(decoding: try Data(contentsOf: folder.appendingPathComponent(name)), as: UTF8.self)
                .replacingOccurrences(of: "someone@example.com", with: "")
            #expect(!text.contains(NSHomeDirectory()), "\(name) names the real home")
            for (pattern, what) in AgentScriptTests.personalPatterns {
                #expect(text.range(of: pattern, options: .regularExpression) == nil, "\(name) holds \(what)")
            }
            #expect(text.range(of: Self.recordedId, options: .regularExpression) == nil, "\(name) holds a recorded id")
        }
    }

    @Test func theExitKeepsHowManyLinesTheTransportLost() {
        var mapper = H.mapper()
        let exit = AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "\u{1B}[31mboom", lost: 4)
        #expect(mapper.processEnded(exit, at: t0) == [
            .exited(AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "boom", lost: 4)),
        ])
    }

    @Test func theRecordedIdScanCatchesARealLookingId() {
        for leak in ["toolu_01A9bCdEfGhIjKlMnOpQrStU", "msg_01XyZ7abcDEF89ghiJKL0mnoP", #"{"id":"req_011CabcdEFGH2345ijklMNOP"}"#] {
            #expect(leak.range(of: Self.recordedId, options: .regularExpression) != nil, "\(leak)")
        }
        for placeholder in ["msg_000000000000000000000101", "toolu_01", "toolu_f1", "request_id", "msg_01"] {
            #expect(placeholder.range(of: Self.recordedId, options: .regularExpression) == nil, "\(placeholder)")
        }
    }

    @Test func aRecordedTurnMapsEndToEnd() throws {
        // One live turn, redacted: the streamed pieces and the final text share one item id.
        let sent = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000108"))
        var mapper = ClaudeEventMapper(sessionId: "s1") { $0 == sent }
        let events = try ClaudeFixtures.lines("claude/lines-live-turn").flatMap { line in
            mapper.map(try #require(ClaudeInbound.decode(line)), at: t0)
        }
        let reply = "msg_000000000000000000000101:t0"
        // The recorded reset is before the test's clock, so it is left out.
        let week = try #require(UsageWindow(usedPercent: 80, resetsAt: nil, windowMinutes: 10_080, observedAt: t0))
        #expect(events == [
            .inputState(clientId: sent, .queued),
            .inputState(clientId: sent, .delivered),
            .turnStarted(id: nil),
            .ready(AgentReady(
                conversationId: "00000000-0000-4000-8000-000000000103", model: "claude-haiku-5-5", mode: .rules,
                cliVersion: "2.1.332", subscription: nil)),
            .mcp([McpServerInfo(name: "example-server", state: .pending, toolCount: nil)]),
            .item(TimelineItem(id: "00000000-0000-4000-8000-000000000108", at: t0, kind: .userMessage(text: "Reply with the word hi"))),
            .textDelta(itemId: reply, text: "h"),
            .textDelta(itemId: reply, text: "i"),
            .item(TimelineItem(id: reply, at: t0, kind: .assistantText(text: "hi"))),
            .limits(AgentLimits(windows: [week], rejected: false, observedAt: t0)),
            H.metrics(0.009821600000000002, context: 49_103.0 / 1_000_000 * 100),
            H.ended(.completed),
        ])
    }

    @Test func aSessionThatAnnouncedReadyIsNotAnnouncedAgain() {
        var mapper = H.mapper()
        mapper.readyAnnounced(model: "claude-opus-5-5", conversation: H.conversation)
        // The first init then reports only what differs from the handshake.
        #expect(mapper.map(H.initLine(), at: t0) == [.turnStarted(id: nil), H.metrics(nil), .mcp([])])
        var same = H.mapper()
        same.readyAnnounced(model: "claude-haiku-5-5", conversation: H.conversation)
        #expect(same.map(H.initLine(), at: t0) == [.turnStarted(id: nil), .mcp([])])
        var unnamed = H.mapper()
        unnamed.readyAnnounced(model: "not a model", conversation: H.conversation)
        #expect(unnamed.map(H.initLine(), at: t0) == [.turnStarted(id: nil), H.metrics(nil), .mcp([])])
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
            + #"{"name":"y","status":"disabled"},{"name":"z","status":"odd"},{"name":"cf","status":"failed"},{"name":"\u202e","status":"pending"}]"#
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
        _ = mapper.map(H.initLine(cwd: "/ws/.hidden/a..b"), at: t0)
        #expect(mapper.lastCwd == "/ws/.hidden/a..b")
        let odd = ["relative/path", #"/ws\u202e"#, "/" + String(repeating: "a", count: 1_100), "", "/ws/../etc", "/ws/./x", "/ws/.."]
        for bad in odd {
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
        #expect(mapper.map(H.userReplay(H.alsoOurs, content: #""\u202e""#), at: t0).isEmpty)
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
        // Each is dated when the host first heard of it.
        let shell = BackgroundTaskInfo(id: "bk1", kind: .shell, summary: "gh run watch", startedAt: t0)
        let agent = BackgroundTaskInfo(id: "ag1", kind: .agent, summary: "Review", startedAt: t0)
        let odd = BackgroundTaskInfo(id: "odd", kind: .unknown, summary: "", startedAt: t0)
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
        let uuid = "00000000-0000-4000-8000-000000000020"
        let counted = mapper.map(
            H.system("compact_boundary", #""uuid":"\#(uuid)","compact_metadata":{"pre_tokens":49692,"post_tokens":14888}"#), at: t0)
        #expect(counted == [
            .notice(.compacted("49692 → 14888 tokens")),
            .item(TimelineItem(id: "notice:claude:\(uuid)", at: t0, kind: .notice(text: "Conversation compacted (49692 → 14888 tokens)"))),
        ])
        for metadata in ["", #""compact_metadata":{"pre_tokens":-1,"post_tokens":3}"#, #""compact_metadata":{"pre_tokens":5,"post_tokens":-3}"#, #""compact_metadata":{"pre_tokens":5}"#] {
            let plain = mapper.map(H.system("compact_boundary", metadata), at: t1)
            #expect(plain.first == .notice(.compacted(nil)))
            #expect(H.items(plain).map(\.kind) == [.notice(text: "Conversation compacted")])
        }
        // The id is the line's own: the same line read again is the same row, whatever came
        // between, and a line without a uuid has a digest of itself.
        let again = H.items(mapper.map(H.system("compact_boundary", #""uuid":"\#(uuid)""#), at: t1)).map(\.id)
        #expect(again == ["notice:claude:\(uuid)"])
        let digest = H.items(mapper.map(H.system("compact_boundary"), at: t1)).map(\.id)
        #expect(digest == H.items(mapper.map(H.system("compact_boundary"), at: t0)).map(\.id))
        #expect(digest.first?.count == "notice:claude:".count + 16 && digest != again)
    }

    @Test func aFailedHookIsAQuietNoticeNeverText() {
        var mapper = H.mapper()
        let secret = #""stdout":"TOKEN=abc","stderr":"oops""#
        #expect(mapper.map(H.system("hook_response", #""hook_name":"Pre\u202eToolUse:Bash","outcome":"error",\#(secret)"#), at: t0)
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
