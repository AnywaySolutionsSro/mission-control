import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2: app-server's notifications as `AgentEvent`s: turns, the process ending, errors,
/// usage, MCP servers, notices and hooks. Items are in `CodexItemMappingTests`.
struct CodexEventMapperTests {
    typealias M = CodexMapping
    let t0 = CodexMapping.t0
    let t1 = CodexMapping.t1

    // MARK: A turn

    @Test func aCommandStartsStreamsAndCompletes() throws {
        var mapper = CodexEventMapper(sessionId: "s1")
        let events = try M.feed("lines-turn", into: &mapper)
        let calls = events.compactMap(\.codexToolCall)
        #expect(calls.map(\.status) == [.running, .running, .succeeded])
        #expect(calls.last?.detail?.hasSuffix("hi\n") == true)
        #expect(calls.map(\.summary) == ["echo hi", "echo hi", "echo hi"])
        #expect(calls.last?.durationMs == 42)
        #expect(events.first == .turnStarted(id: "turn-1"))
        #expect(events.last == .turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(events.contains(.textDelta(itemId: "msg-1", text: "do")))
        #expect(events.contains(.item(TimelineItem(id: "msg-1", at: t0, kind: .assistantText(text: "done")))))
        #expect(events.contains(.metrics(SessionMetrics(model: nil, contextUsedPercent: 53_094.0 / 272_000 * 100, costUSD: nil))))
        #expect(mapper.activeTurnId == nil)
    }

    @Test func turnCompletedClosesAnItemThatNeverCompleted() {
        var mapper = M.mapperWithRunningCommand("exec-1")
        #expect(mapper.activeTurnId == "t1")
        let events = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "interrupted"]]), at: t1)
        #expect(events.first?.codexToolCall?.toolUseId == "exec-1")
        #expect(events.first?.codexToolCall?.status == .failed)
        #expect(events.first?.codexItem?.at == t0)
        #expect(events.last == .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)))
        #expect(events.count == 2)
        // Nothing is left to close a second time.
        #expect(mapper.processEnded(M.crashed, at: t1) == [.exited(M.crashed)])
    }

    @Test func unauthorizedAsksForSignIn() {
        var mapper = M.mapperInTurn()
        let error = M.notification("error", [
            "error": ["message": "Sign in again", "codexErrorInfo": "unauthorized"], "willRetry": false, "threadId": "thr-1", "turnId": "t1",
        ])
        #expect(mapper.map(error, at: t0) == [.notice(.authRequired)])
        // The turn then fails with what the error said, and the notice is not repeated.
        let ended = mapper.map(M.notification("turn/completed", [
            "turn": ["id": "t1", "status": "failed", "error": ["message": "Sign in again", "codexErrorInfo": "unauthorized"]],
        ]), at: t1)
        #expect(ended == [.turnEnded(TurnEnd(outcome: .failed(.auth, "Sign in again"), startedByAgent: false))])
    }

    @Test func hooksAreQuietAndNeverConversationText() {
        var mapper = M.mapperInTurn()
        let failed: JSONValue = ["threadId": "thr-1", "run": [
            "eventName": "stop", "status": "failed", "entries": [["kind": "error", "text": "\u{1B}[31mhook returned invalid JSON"]],
        ]]
        #expect(mapper.map(M.notification("hook/completed", failed), at: t0) == [.notice(.warning("hook-failed: stop"))])
        #expect(mapper.map(M.notification("hook/started", failed), at: t0).isEmpty)
        #expect(mapper.map(M.notification("hook/completed", ["run": ["eventName": "stop", "status": "completed"]]), at: t0).isEmpty)
    }

    // MARK: Turns

    @Test func aTurnThatStartsOverAnotherEndsItFirst() {
        var mapper = M.mapperWithRunningCommand("exec-1")
        let next = M.notification("turn/started", ["turn": ["id": "t2", "status": "inProgress"]])
        let events = mapper.map(next, at: t1)
        #expect(events.map(\.codexToolCall?.status) == [.failed, nil, nil])
        #expect(events.suffix(2) == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .turnStarted(id: "t2")])
        #expect(mapper.activeTurnId == "t2")
        // The same turn starting again, or one whose id cannot be used, changes nothing.
        #expect(mapper.map(next, at: t1).isEmpty)
        #expect(mapper.map(M.notification("turn/started", ["turn": ["id": "bad id"]]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("turn/started", ["turn": [:]]), at: t1).isEmpty)
        #expect(mapper.activeTurnId == "t2")
    }

    @Test func onlyTheRunningTurnsEndIsAnEnd() {
        var mapper = M.mapperInTurn()
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["id": "t0", "status": "completed"]]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["status": "completed"]]), at: t1).isEmpty)
        #expect(mapper.activeTurnId == "t1")
        // A status this version does not know is not a success.
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "paused"]]), at: t1)
            == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "completed"]]), at: t1).isEmpty)
    }

    @Test func aFailedTurnSaysWhy() {
        func failed(_ turnError: JSONValue?, after error: JSONValue? = nil) -> [AgentEvent] {
            var mapper = M.mapperInTurn()
            var events: [AgentEvent] = []
            if let error { events += mapper.map(M.notification("error", ["error": error, "willRetry": false]), at: t0) }
            var turn: [String: JSONValue] = ["id": "t1", "status": "failed"]
            turn["error"] = turnError
            return events + mapper.map(M.notification("turn/completed", ["turn": .object(turn)]), at: t1)
        }
        func ended(_ kind: TurnEnd.FailureKind, _ text: String) -> AgentEvent {
            .turnEnded(TurnEnd(outcome: .failed(kind, text), startedByAgent: false))
        }
        #expect(failed(nil) == [ended(.other, "The turn failed")])
        #expect(failed(.null) == [ended(.other, "The turn failed")])
        #expect(failed(["message": "Too long", "codexErrorInfo": "contextWindowExceeded"]) == [ended(.context, "Too long")])
        #expect(failed(["message": "\u{1B}[31mBoom\u{1B}[0m\nline two", "codexErrorInfo": ["httpConnectionFailed": ["httpStatusCode": 500]]])
            == [ended(.other, "Boom")])
        // The turn's own error may come without a message: what the notification said is kept.
        #expect(failed(["message": "", "codexErrorInfo": "other"], after: ["message": "Network down"]) == [ended(.other, "Network down")])
        #expect(failed(nil, after: ["message": "Network down", "codexErrorInfo": "serverOverloaded"]) == [ended(.other, "Network down")])
        #expect(failed(["message": ""]) == [ended(.other, "The turn failed")])
        #expect(failed(["codexErrorInfo": "other"]) == [ended(.other, "The turn failed")])
        let long = failed(["message": .string(String(repeating: "x", count: 5_000))])
        #expect(long == [ended(.other, String(repeating: "x", count: 299) + "…")])
    }

    @Test func aUsedUpLimitRejectsAndFailsTheTurn() {
        var mapper = M.mapperInTurn()
        _ = mapper.limitsReported(["primary": ["usedPercent": 97]], at: t0)
        let error = M.notification("error", ["error": ["message": "You hit your limit", "codexErrorInfo": "usageLimitExceeded"], "willRetry": false])
        let window = UsageWindow(usedPercent: 97, resetsAt: nil, windowMinutes: nil, observedAt: t0)!
        #expect(mapper.map(error, at: t1) == [.limits(AgentLimits(windows: [window], rejected: true, observedAt: t1))])
        #expect(mapper.map(error, at: t1).isEmpty)
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "failed"]]), at: t1)
            == [.turnEnded(TurnEnd(outcome: .failed(.usageLimit, "You hit your limit"), startedByAgent: false))])
        // Without any reading yet, the limits are still reported as used up.
        var fresh = M.mapperInTurn()
        #expect(fresh.map(error, at: t1) == [.limits(AgentLimits(windows: [], rejected: true, observedAt: t1))])
    }

    @Test func anErrorCodexRetriesIsNotAFailure() {
        var mapper = M.mapperInTurn()
        let retried = M.notification("error", ["error": ["message": "Reconnecting", "codexErrorInfo": "unauthorized"], "willRetry": true])
        #expect(mapper.map(retried, at: t0).isEmpty)
        #expect(mapper.map(M.notification("error", ["willRetry": false]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "completed"]]), at: t1)
            == [.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))])
    }

    @Test func anErrorBetweenTurnsIsNotTheNextTurnsFailure() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let stale = M.notification("error", ["error": ["message": "Old trouble", "codexErrorInfo": "unauthorized"], "willRetry": false])
        #expect(mapper.map(stale, at: t0) == [.notice(.authRequired)])
        _ = mapper.map(M.notification("turn/started", ["turn": ["id": "t1"]]), at: t0)
        #expect(mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "failed"]]), at: t1)
            == [.turnEnded(TurnEnd(outcome: .failed(.other, "The turn failed"), startedByAgent: false))])
    }

    // MARK: The process ending

    @Test func theProcessEndingClosesEverything() throws {
        var mapper = M.mapperWithRunningCommand("exec-1")
        let asked = try CodexFixture.messages("lines-approvals")[0]
        #expect(mapper.map(asked, at: t0).count == 1)
        let exit = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "\u{1B}[31mpanic\u{1B}[0m at \u{202E}main\n")
        let events = mapper.processEnded(exit, at: t1)
        #expect(events.count == 4)
        #expect(events[0].codexToolCall?.status == .failed)
        #expect(events[1] == .approvalCancelled(AgentRequestID(raw: "0")))
        #expect(events[2] == .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)))
        #expect(events[3] == .exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "panic at main\n")))
        #expect(mapper.activeTurnId == nil)
        // Nothing follows: not a second exit, not an event, not a late answer.
        #expect(mapper.processEnded(exit, at: t1).isEmpty)
        #expect(mapper.map(asked, at: t1).isEmpty)
        #expect(mapper.takeRequest(AgentRequestID(raw: "0")) == nil)
        #expect(mapper.threadOpened(["thread": ["id": .string(M.thread)]], mode: .rules, subscription: nil).isEmpty)
        #expect(mapper.limitsReported(["primary": ["usedPercent": 1]], at: t1).isEmpty)
        #expect(mapper.serversListed([["name": "zoo"]]).isEmpty)
    }

    // MARK: The thread

    @Test func theThreadIsReadyOnlyWithAUuid() {
        var mapper = CodexEventMapper(sessionId: "s1")
        for bad in ["thr-1", "../../etc/passwd", "-rf", "", M.thread + " ", M.thread + "\n", "01a223fb00007000800000000000000000001"] {
            #expect(mapper.threadOpened(["thread": ["id": .string(bad)], "model": "gpt-6.2-astra"], mode: .rules, subscription: "chatgpt").isEmpty)
        }
        #expect(mapper.threadOpened(["model": "gpt-6.2-astra"], mode: .rules, subscription: nil).isEmpty)
        #expect(mapper.threadId == nil)
        let result: JSONValue = ["thread": ["id": .string(M.thread), "cliVersion": "0.172.0", "model": "ignored"], "model": "gpt-6.2-astra"]
        #expect(mapper.threadOpened(result, mode: .plan, subscription: "chat\u{202E}gpt") == [
            .ready(AgentReady(conversationId: M.thread, model: "gpt-6.2-astra", mode: .plan, cliVersion: "0.172.0", subscription: "chatgpt")),
            .metrics(SessionMetrics(model: "gpt-6.2-astra", contextUsedPercent: nil, costUSD: nil)),
        ])
        #expect(mapper.threadId == M.thread)
        #expect(mapper.model == "gpt-6.2-astra")
        // A model or version that is not a plain name is not passed on.
        let odd: JSONValue = ["thread": ["id": .string(M.thread), "cliVersion": "0.172.0; rm -rf", "model": "--flag"]]
        #expect(mapper.threadOpened(odd, mode: .rules, subscription: nil).first
            == .ready(AgentReady(conversationId: M.thread, model: nil, mode: .rules, cliVersion: nil, subscription: nil)))
    }

    @Test func anotherThreadsNotificationsAreNotShown() {
        var mapper = CodexEventMapper(sessionId: "s1")
        _ = mapper.threadOpened(["thread": ["id": .string(M.thread)]], mode: .rules, subscription: nil)
        let other = "01a223fb-0000-7000-8000-000000000002"
        let message: JSONValue = ["type": "agentMessage", "id": "msg-1", "text": "from a subagent"]
        #expect(mapper.map(M.notification("item/completed", ["item": message, "threadId": .string(other)]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("turn/started", ["threadId": .string(other), "turn": ["id": "t9"]]), at: t0).isEmpty)
        #expect(mapper.activeTurnId == nil)
        #expect(mapper.map(M.notification("item/completed", ["item": message, "threadId": .string(M.thread)]), at: t0).count == 1)
        // A notification that names no thread is the session's.
        #expect(mapper.map(M.notification("warning", ["message": "careful"]), at: t0) == [.notice(.warning("careful"))])
    }

    @Test func responsesMapToNothing() {
        var mapper = M.mapperInTurn()
        #expect(mapper.map(.result(id: .number(1), ["turn": ["id": "t1"]]), at: t0).isEmpty)
        #expect(mapper.map(.error(id: .number(1), code: -32_600, message: "no active turn to steer"), at: t0).isEmpty)
        #expect(mapper.map(M.notification("deprecationNotice", ["summary": "old"]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("thread/realtime/started", [:]), at: t0).isEmpty)
    }

    // MARK: Usage and servers

    @Test func tokenUsageBecomesMetricsWithTheThreadsModel() {
        var mapper = CodexEventMapper(sessionId: "s1")
        _ = mapper.threadOpened(["thread": ["id": .string(M.thread)], "model": "gpt-6.2-astra"], mode: .rules, subscription: nil)
        let usage = M.notification("thread/tokenUsage/updated", ["tokenUsage": ["last": ["totalTokens": 27_200], "modelContextWindow": 272_000]])
        #expect(mapper.map(usage, at: t0) == [.metrics(SessionMetrics(model: "gpt-6.2-astra", contextUsedPercent: 10, costUSD: nil))])
        #expect(mapper.map(M.notification("thread/tokenUsage/updated", ["tokenUsage": ["last": [:]]]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("thread/tokenUsage/updated", [:]), at: t0).isEmpty)
        // A reroute changes the model that later metrics name.
        #expect(mapper.map(M.notification("model/rerouted", ["fromModel": "gpt-6.2-astra", "toModel": "gpt-6.2-sol", "reason": "highRiskCyberActivity"]), at: t0)
            == [.notice(.modelRerouted("gpt-6.2-sol"))])
        #expect(mapper.map(usage, at: t0) == [.metrics(SessionMetrics(model: "gpt-6.2-sol", contextUsedPercent: 10, costUSD: nil))])
        #expect(mapper.map(M.notification("model/rerouted", ["toModel": "\u{1B}[31m evil"]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("model/rerouted", [:]), at: t0).isEmpty)
        #expect(mapper.model == "gpt-6.2-sol")
    }

    @Test func aSparseLimitsUpdateKeepsTheOtherWindow() {
        var mapper = CodexEventMapper(sessionId: "s1")
        func window(_ percent: Double, at: Date) -> UsageWindow { UsageWindow(usedPercent: percent, resetsAt: nil, windowMinutes: nil, observedAt: at)! }
        let both = M.notification("account/rateLimits/updated", ["rateLimits": ["primary": ["usedPercent": 10], "secondary": ["usedPercent": 20]]])
        #expect(mapper.map(both, at: t0) == [.limits(AgentLimits(windows: [window(10, at: t0), window(20, at: t0)], rejected: false, observedAt: t0))])
        let sparse: JSONValue = ["primary": ["usedPercent": 30], "secondary": .null, "rateLimitReachedType": "rate_limit_reached"]
        #expect(mapper.limitsReported(sparse, at: t1) == [.limits(AgentLimits(windows: [window(30, at: t1), window(20, at: t1)], rejected: true, observedAt: t1))])
        // The reached flag is the snapshot's own: the next one clears it.
        #expect(mapper.limitsReported(["secondary": ["usedPercent": 21]], at: t1)
            == [.limits(AgentLimits(windows: [window(30, at: t1), window(21, at: t1)], rejected: false, observedAt: t1))])
        var empty = CodexEventMapper(sessionId: "s2")
        #expect(empty.limitsReported(nil, at: t0).isEmpty)
        #expect(empty.map(M.notification("account/rateLimits/updated", ["rateLimits": ["planType": "pro"]]), at: t0).isEmpty)
    }

    @Test func mcpServersAreALevel() {
        var mapper = CodexEventMapper(sessionId: "s1")
        func status(_ name: String, _ status: String) -> [AgentEvent] {
            mapper.map(M.notification("mcpServer/startupStatus/updated", ["name": .string(name), "status": .string(status), "threadId": .null]), at: t0)
        }
        #expect(status("zoo", "starting") == [.mcp([McpServerInfo(name: "zoo", state: .pending, toolCount: nil)])])
        #expect(status("zoo", "starting").isEmpty)
        #expect(status("node_repl", "failed") == [.mcp([
            McpServerInfo(name: "zoo", state: .pending, toolCount: nil), McpServerInfo(name: "node_repl", state: .failed, toolCount: nil),
        ])])
        #expect(status("zoo", "ready").first == .mcp([
            McpServerInfo(name: "zoo", state: .connected, toolCount: nil), McpServerInfo(name: "node_repl", state: .failed, toolCount: nil),
        ]))
        #expect(status("node_repl", "cancelled").count == 1)
        #expect(status("node_repl", "levitating").first == .mcp([
            McpServerInfo(name: "zoo", state: .connected, toolCount: nil), McpServerInfo(name: "node_repl", state: .unknown, toolCount: nil),
        ]))
        #expect(status("\u{1B}[31m", "ready").isEmpty)
        #expect(mapper.map(M.notification("mcpServer/startupStatus/updated", ["status": "ready"]), at: t0).isEmpty)
        // The list replaces the set; a server it does not describe keeps the state its start reported.
        let listed = mapper.serversListed([
            ["name": "zoo", "authStatus": "oAuth", "tools": ["feed": [:], "pet": [:]]],
            ["name": "zoo", "authStatus": "oAuth", "tools": [:]],
            ["name": "docs", "authStatus": "notLoggedIn", "tools": "none"],
            ["name": "new", "authStatus": "unsupported"], ["name": ""], ["authStatus": "oAuth"],
            ["name": "a", "runtimeStatus": "notStarted"], ["name": "b", "runtimeStatus": "starting"], ["name": "c", "runtimeStatus": "connected"],
            ["name": "d", "runtimeStatus": "authenticationRequired"], ["name": "e", "runtimeStatus": "failed"],
            ["name": "f", "runtimeStatus": "cancelled"], ["name": "g", "runtimeStatus": "disabled"],
        ])
        #expect(listed == [.mcp([
            McpServerInfo(name: "zoo", state: .connected, toolCount: 2), McpServerInfo(name: "docs", state: .needsAuth, toolCount: nil),
            McpServerInfo(name: "new", state: .unknown, toolCount: nil),
            McpServerInfo(name: "a", state: .pending, toolCount: nil), McpServerInfo(name: "b", state: .pending, toolCount: nil),
            McpServerInfo(name: "c", state: .connected, toolCount: nil), McpServerInfo(name: "d", state: .needsAuth, toolCount: nil),
            McpServerInfo(name: "e", state: .failed, toolCount: nil), McpServerInfo(name: "f", state: .disabled, toolCount: nil),
            McpServerInfo(name: "g", state: .disabled, toolCount: nil),
        ])])
        // A start report keeps the tool count the list gave.
        #expect(status("zoo", "failed").first?.servers?.first == McpServerInfo(name: "zoo", state: .failed, toolCount: 2))
    }

    @Test func theServerSetIsBounded() {
        var mapper = CodexEventMapper(sessionId: "s1")
        var last: [AgentEvent] = []
        for index in 0..<(CodexEventMapper.maxServers + 10) {
            last = mapper.map(M.notification("mcpServer/startupStatus/updated", ["name": .string("s\(index)"), "status": "ready"]), at: t0)
        }
        #expect(last.isEmpty)
        let many = (0..<300).map { JSONValue.object(["name": .string("n\($0)")]) }
        #expect(mapper.serversListed(many).first?.servers?.count == CodexEventMapper.maxServers)
    }

    // MARK: Notices

    @Test func warningsAreOnePlainLine() {
        var mapper = M.mapperInTurn()
        #expect(mapper.map(M.notification("warning", ["message": "\u{1B}[33mCareful\u{1B}[0m \u{202E}now\nsecond line"]), at: t0) == [.notice(.warning("Careful now"))])
        #expect(mapper.map(M.notification("guardianWarning", ["message": "Watch out"]), at: t0) == [.notice(.warning("Watch out"))])
        #expect(mapper.map(M.notification("configWarning", ["summary": "Unknown key", "details": "x"]), at: t0) == [.notice(.warning("Unknown key"))])
        #expect(mapper.map(M.notification("warning", ["message": ""]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("warning", [:]), at: t0).isEmpty)
        let long = mapper.map(M.notification("warning", ["message": .string(String(repeating: "w", count: 9_000))]), at: t0)
        #expect(long == [.notice(.warning(String(repeating: "w", count: 299) + "…"))])
    }

    @Test func aHookThatBlocksOrStopsIsACodeNotItsOutput() {
        var mapper = M.mapperInTurn()
        func ended(_ status: String, _ event: JSONValue) -> [AgentEvent] {
            mapper.map(M.notification("hook/completed", ["run": ["status": .string(status), "eventName": event, "statusMessage": "secret text"]]), at: t0)
        }
        #expect(ended("blocked", "preToolUse") == [.notice(.warning("hook-blocked: preToolUse"))])
        #expect(ended("stopped", "stop") == [.notice(.warning("hook-stopped: stop"))])
        // An event name this version does not know is the agent's text: left out.
        #expect(ended("failed", "\u{1B}[31mevil") == [.notice(.warning("hook-failed"))])
        #expect(ended("failed", 3) == [.notice(.warning("hook-failed"))])
        #expect(ended("running", "stop").isEmpty)
        #expect(ended("exploded", "stop").isEmpty)
        #expect(mapper.map(M.notification("hook/completed", [:]), at: t0).isEmpty)
    }
}

private extension AgentEvent {
    var servers: [McpServerInfo]? {
        guard case .mcp(let servers) = self else { return nil }
        return servers
    }
}
