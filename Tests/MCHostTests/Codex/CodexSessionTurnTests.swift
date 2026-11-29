import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Messages, steers, interrupts and settings of a running `CodexSession`.
@Suite(.timeLimit(.minutes(2))) struct CodexSessionTurnTests {
    typealias H = CodexHarness

    private func turnEnded(_ events: [AgentEvent]) -> Bool {
        events.contains { if case .turnEnded = $0 { true } else { false } }
    }

    // MARK: Turns

    @Test func aMessageStartsATurnWithTheWholePolicy() async throws {
        let harness = try await H.started(["codex/turn"])
        let id = UUID()
        #expect(try await harness.session.send(codexInput("go", id: id)) == .startedTurn)
        #expect(harness.written.last?["method"] == "turn/start")
        #expect(harness.written.last?["params"] == [
            "threadId": .string(H.thread), "input": [["type": "text", "text": "go", "text_elements": []]],
            "collaborationMode": ["mode": "default", "settings": ["model": "gpt-6.2-astra", "reasoning_effort": "high"]],
            "approvalPolicy": "on-request", "sandboxPolicy": ["type": "workspaceWrite", "networkAccess": false],
            "model": "gpt-6.2-astra", "effort": "high", "clientUserMessageId": .string(id.uuidString.lowercased()),
        ])
        await harness.events.wait(turnEnded)
        let events = harness.events.all
        #expect(events.contains(.turnStarted(id: "turn-1")))
        #expect(events.contains(.inputState(clientId: id, .delivered)))
        #expect(events.contains(.textDelta(itemId: "msg-1", text: "do")))
        #expect(events.contains { $0.codexItem?.id == id.uuidString.lowercased() })
        #expect(events.contains { if case .metrics(let metrics) = $0 { metrics.contextUsedPercent != nil } else { false } })
        // The user asked for this turn.
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: false)])
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func aMessageDuringATurnSteersIt() async throws {
        let harness = try await H.started(["codex/steer"])
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        let id = UUID()
        #expect(try await harness.session.send(codexInput("also", id: id)) == .injected)
        #expect(harness.written.last?["method"] == "turn/steer")
        #expect(harness.written.last?["params"]?["expectedTurnId"] == "turn-1")
        #expect(harness.written.last?["params"] == [
            "threadId": .string(H.thread), "expectedTurnId": "turn-1", "input": [["type": "text", "text": "also", "text_elements": []]],
            "clientUserMessageId": .string(id.uuidString.lowercased()),
        ])
        #expect(harness.methods.filter { $0 == "turn/start" }.count == 1)
        await harness.events.wait(turnEnded)
        #expect(harness.events.all.contains(.inputState(clientId: id, .delivered)))
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The turn's id comes with the answer to `turn/start`: a message sent before `turn/started`
    /// arrives still steers that turn, and does not start a second one.
    @Test func aMessageRightAfterTheFirstSteersTheTurnThatWasJustStarted() async throws {
        let harness = try await H.started([], then: [
            CodexStep.expect("turn/start"), CodexStep.reply(["turn": ["id": "turn-9", "status": "inProgress"]]),
            CodexStep.expect("turn/steer"), CodexStep.reply(["turnId": "turn-9"]),
        ])
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        #expect(try await harness.session.send(codexInput("also")) == .injected)
        #expect(harness.written.last?["params"]?["expectedTurnId"] == "turn-9")
    }

    @Test func aTurnThatAlreadyEndedIsNotSteered() async throws {
        // `turn/started` and `turn/completed` reach the session before the answer to `turn/start` does.
        let started = CodexStep.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-1"]])
        let harness = try await H.started([], then: [
            CodexStep.expect("turn/start"), started, CodexStep.turnEnds(), CodexStep.reply(["turn": ["id": "turn-1"]]),
        ] + CodexStep.turnStarts("turn-2"))
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        #expect(try await harness.session.send(codexInput("next")) == .startedTurn)
        #expect(harness.methods.suffix(2) == ["turn/start", "turn/start"])
    }

    @Test func aSteerThatFindsNoTurnStartsOne() async throws {
        let harness = try await H.started(["codex/steer-idle"])
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        #expect(try await harness.session.send(codexInput("also")) == .startedTurn)
        #expect(harness.methods.suffix(3) == ["turn/start", "turn/steer", "turn/start"])
        let steer = try #require(harness.written.dropLast().last)
        let retried = try #require(harness.written.last)
        #expect(retried["params"]?["input"] == steer["params"]?["input"])
        #expect(retried["params"]?["input"] == [["type": "text", "text": "also", "text_elements": []]])
        #expect(retried["params"]?["clientUserMessageId"] == steer["params"]?["clientUserMessageId"])
        #expect(retried["params"]?["sandboxPolicy"]?["type"] == "workspaceWrite")
        await harness.events.wait { $0.contains(.turnStarted(id: "turn-2")) }
        let turns = harness.events.all.filter {
            switch $0 {
            case .turnStarted, .turnEnded: true
            default: false
            }
        }
        #expect(turns.prefix(3) == [
            .turnStarted(id: "turn-1"), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .turnStarted(id: "turn-2"),
        ])
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func aSteerRefusedForAnotherReasonIsNotRetried() async throws {
        for (code, message) in [(-32_600, "expected turn id does not match"), (-32_603, "no active turn to steer")] {
            let harness = try await H.started([], then: CodexStep.turnStarts() + [CodexStep.expect("turn/steer"), CodexStep.error(code, message)])
            _ = try await harness.session.send(codexInput("go"))
            await #expect(throws: AgentFailure.refused("rpc error \(code)")) { _ = try await harness.session.send(codexInput("also")) }
            #expect(harness.methods.filter { $0 == "turn/start" }.count == 1)
            #expect(!harness.log.lines.joined().contains(message))
        }
    }

    @Test func aSteerThatGetsNoAnswerBecauseTheProcessEndedThrows() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts() + [CodexStep.expect("turn/steer"), .exit(0, stderr: "")])
        _ = try await harness.session.send(codexInput("go"))
        await #expect(throws: AgentFailure.notRunning) { _ = try await harness.session.send(codexInput("also")) }
        #expect(harness.methods.filter { $0 == "turn/start" }.count == 1)
    }

    @Test func aTurnCodexRefusesToStartThrowsAndIsNotCountedAsTheUsers() async throws {
        let started = CodexStep.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-5"]])
        let harness = try await H.started([], then: [CodexStep.expect("turn/start"), CodexStep.error(-32_000, "model overloaded"), started, CodexStep.turnEnds("turn-5")])
        await #expect(throws: AgentFailure.refused("rpc error -32000")) { _ = try await harness.session.send(codexInput("go")) }
        // A turn that then begins without a `turn/start` of Octopod's is the agent's own.
        await harness.events.wait(turnEnded)
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: true)])
    }

    @Test func aTurnNeedsAModel() async throws {
        let steps = Array(AgentScript.fixture("codex/handshake").steps.prefix(9)) + [
            CodexStep.reply(["thread": ["id": .string(H.thread)], "sandbox": ["type": "readOnly"]]),
        ] + AgentScript.fixture("codex/handshake-reads").steps + CodexStep.turnStarts()
        let harness = H.make([], then: steps, folderTrusted: false)
        try await harness.session.start()
        await #expect(throws: AgentFailure.refused("no model")) { _ = try await harness.session.send(codexInput("go")) }
        #expect(!harness.methods.contains("turn/start"))
        try await harness.session.apply(.model("gpt-6.2-sol"))
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        #expect(harness.written.last?["params"]?["model"] == "gpt-6.2-sol")
        #expect(harness.written.last?["params"]?["effort"] == nil)
    }

    // MARK: One at a time, each with a deadline

    @Test func messagesAreSentOneAtATimeAndATimeoutDoesNotEndTheSession() async throws {
        let clock = CodexClock()
        let harness = try await H.started([], then: [CodexStep.expect("turn/start")] + CodexStep.turnStarts("turn-2"), clock: clock)
        let first = Task { () -> AgentFailure? in
            do throws(AgentFailure) {
                _ = try await harness.session.send(codexInput("one"))
                return nil
            } catch { return error }
        }
        #expect(await codexEventually { harness.methods.filter { $0 == "turn/start" }.count == 1 })
        let second = Task { try await harness.session.send(codexInput("two")) }
        try? await Task.sleep(for: .milliseconds(150))
        // The second waits for the first to be answered: nothing more was written.
        #expect(harness.methods.filter { $0 == "turn/start" }.count == 1)
        clock.advance(by: 31)
        #expect(await first.value == .timedOut("turn/start"))
        #expect(try await second.value == .startedTurn)
        #expect(harness.written.last?["params"]?["input"] == [["type": "text", "text": "two", "text_elements": []]])
        #expect(harness.transport.inner.stopCalls == 0)
        #expect(harness.log.lines.contains("codex session s1: requests timed out: 1"))
    }

    @Test func onlySoManyMessagesWait() async throws {
        let harness = try await H.started([], then: [CodexStep.expect("turn/start")])
        let outcomes = Mutex<[AgentFailure]>([])
        let send: @Sendable () async -> Void = {
            do throws(AgentFailure) {
                _ = try await harness.session.send(codexInput("x"))
            } catch { outcomes.withLock { $0.append(error) } }
        }
        let first = Task { await send() }
        #expect(await codexEventually { harness.methods.contains("turn/start") })
        let rest = (0...CodexSession.maxWaitingSenders).map { _ in Task { await send() } }
        #expect(await codexEventually { outcomes.withLock { $0.count } == 1 })
        #expect(outcomes.withLock { $0 } == [.refused("too many messages waiting")])
        _ = await harness.session.stop()
        await first.value
        for task in rest { await task.value }
        let all = outcomes.withLock { $0 }
        #expect(all.count == CodexSession.maxWaitingSenders + 2)
        #expect(all.filter { $0 == .notRunning }.count == CodexSession.maxWaitingSenders + 1)
        #expect(harness.methods.filter { $0 == "turn/start" }.count == 1)
    }

    @Test func onlySoManyRequestsAreOpenAtOnce() async throws {
        let (session, transport, _, _) = try await CodexHandTransport.started()
        transport.silence()
        let replies = Mutex<[RPCCorrelator.Reply]>([])
        let asking = (0..<RPCCorrelator.maxPending).map { _ in
            Task {
                let reply = await session.call(.modelList)
                replies.withLock { $0.append(reply) }
            }
        }
        // The handshake asked once already.
        let asked: @Sendable () -> Int = { transport.written.filter { $0["method"] == "model/list" }.count - 1 }
        #expect(await codexEventually { asked() == RPCCorrelator.maxPending })
        // One more is refused at once, and nothing is written for it.
        #expect(await session.call(.modelList) == .failed(.refused("too many requests")))
        #expect(asked() == RPCCorrelator.maxPending)
        _ = await session.stop()
        for task in asking { await task.value }
        #expect(replies.withLock { $0 } == Array(repeating: .failed(.notRunning), count: RPCCorrelator.maxPending))
    }

    // MARK: Interrupt

    @Test func interruptNamesTheRunningTurn() async throws {
        let harness = try await H.started(["codex/interrupt"])
        _ = try await harness.session.send(codexInput("sleep"))
        try await harness.session.interrupt()
        #expect(harness.written.last == ["id": 10, "method": "turn/interrupt", "params": ["threadId": .string(H.thread), "turnId": "turn-1"]])
        await harness.events.wait(turnEnded)
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .interrupted, startedByAgent: false)])
        // The command that never completed is closed.
        let command = harness.events.all.compactMap(\.codexToolCall).last { $0.toolUseId == "exec-1" }
        #expect(command?.status == ToolCall.Status.failed)
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func withNoTurnThereIsNothingToInterrupt() async throws {
        let harness = try await H.started()
        try await harness.session.interrupt()
        #expect(!harness.methods.contains("turn/interrupt"))
    }

    @Test func anInterruptCodexRefusesThrows() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts() + [CodexStep.expect("turn/interrupt"), CodexStep.error(-32_600, "no such turn")])
        _ = try await harness.session.send(codexInput("go"))
        await #expect(throws: AgentFailure.refused("rpc error -32600")) { try await harness.session.interrupt() }
    }

    // MARK: Settings

    @Test func modeModelAndEffortHoldFromTheNextTurn() async throws {
        let turns = CodexStep.turnStarts("turn-1") + [CodexStep.turnEnds("turn-1")] + CodexStep.turnStarts("turn-2") + [CodexStep.turnEnds("turn-2")]
        let harness = try await H.started([], then: turns)
        try await harness.session.apply(.mode(.plan))
        try await harness.session.apply(.model("gpt-6.2-sol"))
        try await harness.session.apply(.effort("low"))
        _ = try await harness.session.send(codexInput("plan it"))
        let plan = try #require(harness.written.last?["params"])
        #expect(plan["collaborationMode"] == ["mode": "plan", "settings": ["model": "gpt-6.2-sol", "reasoning_effort": "low"]])
        #expect(plan["sandboxPolicy"] == ["type": "readOnly", "networkAccess": false])
        #expect(plan["approvalPolicy"] == "on-request")
        #expect(plan["model"] == "gpt-6.2-sol"); #expect(plan["effort"] == "low")
        await harness.events.wait(turnEnded)
        try await harness.session.apply(.mode(.bypass))
        _ = try await harness.session.send(codexInput("do it"))
        let bypass = try #require(harness.written.last?["params"])
        #expect(bypass["collaborationMode"]?["mode"] == "default")
        #expect(bypass["sandboxPolicy"] == ["type": "workspaceWrite", "networkAccess": false])
        #expect(bypass["approvalPolicy"] == "never")
    }

    @Test func anUnsafeSettingIsRefusedAndChangesNothing() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts())
        for model in ["", "-flag", "gpt 6", "gpt\u{202E}", String(repeating: "m", count: 400), "a/b"] {
            await #expect(throws: AgentFailure.refused("unsafe model")) { try await harness.session.apply(.model(model)) }
            await #expect(throws: AgentFailure.refused("unsafe effort")) { try await harness.session.apply(.effort(model)) }
        }
        await #expect(throws: AgentFailure.unsupported("thinking tokens")) { try await harness.session.apply(.thinkingTokens(1_000)) }
        _ = try await harness.session.send(codexInput("go"))
        #expect(harness.written.last?["params"]?["model"] == "gpt-6.2-astra")
        #expect(harness.written.last?["params"]?["effort"] == "high")
    }

    @Test func anUntrustedFolderNeverSendsAWritableSandbox() async throws {
        let harness = try await H.started(["codex/untrusted"], folderTrusted: false, mode: .acceptEdits)
        _ = try await harness.session.send(codexInput("edit a file"))
        let all = harness.written.map { String(describing: $0) }.joined()
        #expect(!all.contains("workspace-write")); #expect(!all.contains("workspaceWrite")); #expect(!all.contains("danger"))
        #expect(!all.contains("never"))
        await #expect(throws: AgentFailure.refused("Codex does not trust this folder")) { try await harness.session.apply(.mode(.bypass)) }
        #expect(harness.written.last?["params"]?["sandboxPolicy"] == ["type": "readOnly", "networkAccess": false])
        #expect(harness.written.last?["params"]?["approvalPolicy"] == "on-request")
    }

    @Test func noModeWidensAnUntrustedFolder() async throws {
        let turns = (1...3).flatMap { CodexStep.turnStarts("turn-\($0)") + [CodexStep.turnEnds("turn-\($0)")] }
        let harness = try await H.started([], then: turns, folderTrusted: false)
        for (index, mode) in [PermissionMode.rules, .plan, .rules].enumerated() {
            try await harness.session.apply(.mode(mode))
            for wider in [PermissionMode.bypass, .acceptEdits] {
                await #expect(throws: AgentFailure.refused("Codex does not trust this folder")) { try await harness.session.apply(.mode(wider)) }
            }
            // A refused mode changes nothing: the mode is still the one applied before.
            #expect(await harness.session.mode == mode)
            _ = try await harness.session.send(codexInput("edit"))
            #expect(harness.written.last?["params"]?["sandboxPolicy"] == ["type": "readOnly", "networkAccess": false])
            #expect(harness.written.last?["params"]?["approvalPolicy"] == "on-request")
            await harness.events.wait { $0.filter { if case .turnEnded = $0 { true } else { false } }.count == index + 1 }
        }
        let all = harness.written.map { String(describing: $0) }.joined()
        #expect(!all.contains("workspace")); #expect(!all.contains("danger")); #expect(!all.contains("never"))
    }

    // MARK: What a message may be

    @Test func aMessageIsCheckedBeforeItIsSent() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts())
        let session = harness.session
        await #expect(throws: AgentFailure.refused("empty message")) { _ = try await session.send(codexInput("")) }
        let big = String(repeating: "a", count: CodexSession.maxInputBytes + 1)
        await #expect(throws: AgentFailure.refused("message size")) { _ = try await session.send(codexInput(big)) }
        let many = (0...CodexSession.maxMentions).map { Mention(kind: .file, name: "f\($0)", path: "f\($0)") }
        await #expect(throws: AgentFailure.refused("message size")) { _ = try await session.send(codexInput("x", mentions: many)) }
        for path in ["/etc/passwd", "../secret.png", "a/../../b.png", "a//b.png", "./a.png", "a/", "a\u{202E}.png", "a\u{1B}[0m.png", ""] {
            let image = Mention(kind: .image, name: "shot", path: path)
            await #expect(throws: AgentFailure.refused("mention path"), "\(path)") { _ = try await session.send(codexInput("look", mentions: [image])) }
        }
        let pathless = Mention(kind: .image, name: "shot", path: nil)
        await #expect(throws: AgentFailure.refused("mention path")) { _ = try await session.send(codexInput("look", mentions: [pathless])) }
        #expect(!harness.methods.contains("turn/start"))
        // The largest message that fits is sent, with its images as files under the working directory.
        let mentions = [
            Mention(kind: .image, name: "shot", path: "shots/-a b🙂.png"), Mention(kind: .file, name: "main", path: "Sources/main.swift"),
            Mention(kind: .skill, name: "example-skill", path: nil), Mention(kind: .unknown, name: "x", path: "/etc/passwd"),
        ]
        let text = String(repeating: "a", count: CodexSession.maxInputBytes)
        #expect(try await session.send(codexInput(text, mentions: mentions)) == .startedTurn)
        #expect(harness.written.last?["params"]?["input"] == [
            ["type": "text", "text": .string(text), "text_elements": []],
            ["type": "localImage", "path": .string(H.cwd + "/shots/-a b🙂.png")],
            ["type": "mention", "name": "main", "path": .string(H.cwd + "/Sources/main.swift")],
            ["type": "skill", "name": "example-skill", "path": "/tmp/octopod-scripted/codex-home/skills/example-skill/SKILL.md"],
        ])
    }

    /// An agent, an app or a skill Codex did not list is not structured input: the session says so, once.
    @Test func mentionsThatAreSentOnlyAsTextAreSaidOnce() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts() + [
            CodexStep.expect("turn/steer"), CodexStep.reply(["turnId": "turn-1"]), CodexStep.expect("turn/steer"),
            CodexStep.reply(["turnId": "turn-1"]), CodexStep.turnEnds(),
        ])
        let image = Mention(kind: .image, name: "shot", path: "shot.png")
        let file = Mention(kind: .file, name: "main", path: "Sources/main.swift")
        _ = try await harness.session.send(codexInput("look at @shot", mentions: [image]))
        #expect(harness.events.notices.isEmpty)
        _ = try await harness.session.send(codexInput("and @main", mentions: [file, Mention(kind: .skill, name: "review", path: nil)]))
        _ = try await harness.session.send(codexInput("ask @helper", mentions: [Mention(kind: .agent, name: "helper", path: nil), Mention(kind: .app, name: "drive", path: nil)]))
        await #expect(throws: AgentFailure.refused("empty message")) {
            _ = try await harness.session.send(codexInput("", mentions: [Mention(kind: .agent, name: "helper", path: nil)]))
        }
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        #expect(harness.events.notices == [.warning(CodexSession.mentionsAsTextWarning)])
        #expect(harness.written.last?["params"]?["input"] == [["type": "text", "text": "ask @helper", "text_elements": []]])
    }

    // MARK: A process that stopped reading

    @Test func aWriteThatNeverReturnsEndsTheSessionInsteadOfHoldingTheCaller() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts(), writeTimeout: .milliseconds(60))
        harness.transport.hang { $0["method"] == "turn/start" }
        await #expect(throws: AgentFailure.timedOut("write")) { _ = try await harness.session.send(codexInput("go")) }
        await harness.events.waitForEnd()
        #expect(harness.events.notices == [.warning(CodexSession.unresponsiveWarning)])
        #expect(harness.transport.inner.stopCalls == 1)
        #expect(harness.log.lines.contains("codex session s1: write timed out: turn/start"))
        #expect(harness.log.lines.contains("codex session s1: stopped: timed out: write"))
        // Nothing is tried after that: every call fails at once, with the reason.
        harness.transport.hang(nil)
        await #expect(throws: AgentFailure.timedOut("write")) { _ = try await harness.session.send(codexInput("again")) }
        await #expect(throws: AgentFailure.timedOut("write")) { try await harness.session.interrupt() }
        #expect(!harness.methods.contains("turn/start"))
    }

    @Test func aStuckWriteFailsEveryCallThatWaits() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started(writeTimeout: .milliseconds(80))
        transport.silence()
        let waiting = Task { await session.call(.modelList) }
        #expect(await codexEventually { transport.written.filter { $0["method"] == "model/list" }.count == 2 })
        transport.onWrite { _ in await CodexHarness.never() }
        await #expect(throws: AgentFailure.timedOut("write")) { _ = try await session.send(codexInput("go")) }
        #expect(await waiting.value == .failed(.timedOut("write")))
        await events.waitForEnd()
        #expect(transport.stopCalls == 1)
        // `write` itself refuses from now on.
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.write(.initialized, name: "initialized") }
    }

    @Test func twoWritesStuckAtOnceEndTheSessionOnce() async throws {
        let (session, transport, events, log) = try await CodexHandTransport.started(writeTimeout: .milliseconds(80))
        transport.onWrite { _ in await CodexHarness.never() }
        async let first: Void? = try? session.write(.initialized, name: "one")
        async let second: Void? = try? session.write(.initialized, name: "two")
        #expect(await first == nil); #expect(await second == nil)
        await events.waitForEnd()
        // The hand transport's exit says two lines were lost: that is told too.
        #expect(events.notices == [.warning(CodexSession.unresponsiveWarning), .warning(CodexSession.incompleteHistoryWarning)])
        #expect(log.lines.filter { $0.hasSuffix("stopped: timed out: write") }.count == 1)
        #expect(log.lines.filter { $0.contains("write timed out") }.count == 2)
        #expect(transport.stopCalls == 1)
    }

    /// The deadline of a request runs from before its write: a request whose write is slow
    /// is already late when the write returns.
    @Test func aRequestsDeadlineCoversItsWrite() async throws {
        let clock = CodexClock()
        let (session, transport, _, _) = try await CodexHandTransport.started(clock: clock)
        transport.silence()
        transport.onWrite { _ in
            clock.advance(by: 31)
            try? await Task.sleep(for: .milliseconds(250))
            return nil
        }
        #expect(await session.call(.modelList) == .failed(.timedOut("model/list")))
        _ = await session.stop()
    }

    @Test func anImageAloneIsAMessage() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts())
        let image = Mention(kind: .image, name: "shot", path: "shot.png")
        #expect(try await harness.session.send(codexInput("", mentions: [image])) == .startedTurn)
        #expect(harness.written.last?["params"]?["input"] == [["type": "localImage", "path": .string(H.cwd + "/shot.png")]])
    }

    @Test func whatCodexCannotDoSaysSo() async throws {
        let harness = try await H.started()
        let session = harness.session
        // Nothing waits in the queue under this id: a message Codex already took cannot be taken back.
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await session.cancelInput(UUID()) }
        await #expect(throws: AgentFailure.unsupported("thinking tokens")) { try await session.apply(.thinkingTokens(1)) }
        #expect(harness.wroteOnlyTheStart)
    }

    @Test func aSessionThatIsNotRunningRefusesEveryCall() async throws {
        let idle = H.make(H.trustedStart)
        let stopped = try await H.started()
        _ = await stopped.session.stop()
        for session in [idle.session, stopped.session] {
            await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("hi")) }
            await #expect(throws: AgentFailure.notRunning) { try await session.interrupt() }
            await #expect(throws: AgentFailure.notRunning) { try await session.apply(.mode(.plan)) }
            await #expect(throws: AgentFailure.notRunning) { try await session.cancelInput(UUID()) }
            await #expect(throws: AgentFailure.notRunning) { _ = try await session.perform(.mcpList) }
            await #expect(throws: AgentFailure.notRunning) { _ = try await session.searchFiles("main") }
            await #expect(throws: AgentFailure.notRunning) { _ = try await session.history() }
            await #expect(throws: AgentFailure.notRunning) { try await session.answer(AgentRequestID(raw: "0"), with: .deny(message: nil)) }
        }
        #expect(idle.methods.isEmpty)
    }

    // MARK: Writes that fail

    @Test func aLineTheTransportCannotCarryIsRefusedAndAnyOtherFailureMeansNotRunning() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts())
        harness.transport.refuse { _ in .lineTooLong(bytes: 9 << 20) }
        await #expect(throws: AgentFailure.refused("line too long")) { _ = try await harness.session.send(codexInput("go")) }
        harness.transport.refuse { _ in .writeFailed(errno: EPIPE) }
        await #expect(throws: AgentFailure.notRunning) { _ = try await harness.session.send(codexInput("go")) }
        #expect(harness.log.lines.filter { $0 == "codex session s1: write failed: turn/start" }.count == 2)
        // Nothing stays open for a request that was never written.
        harness.transport.refuse(nil)
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        #expect(harness.written.last?["id"] == 11)
    }

    @Test func aMessageWithoutAJSONFormIsNeverALine() {
        #expect(throws: AgentFailure.refused("unencodable")) {
            _ = try CodexSession.line(of: .result(id: .number(1), .number(.infinity)))
        }
        #expect((try? CodexSession.line(of: .initialized)) == Data(#"{"method":"initialized"}"#.utf8))
    }
}
