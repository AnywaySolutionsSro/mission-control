import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: the native commands of a running `CodexSession` that act on its thread, its MCP
/// servers and its settings.
@Suite(.timeLimit(.minutes(2))) struct CodexCommandsTests {
    typealias H = CodexHarness
    typealias S = CodexStep

    static let fork = "00000000-0000-4000-8000-000000000002"
    static let next = "00000000-0000-4000-8000-000000000003"

    static func opened(_ id: String, sandbox: String = "workspaceWrite") -> JSONValue {
        ["thread": ["id": .string(id), "cliVersion": "0.172.0"], "model": "gpt-6.2-astra", "sandbox": ["type": .string(sandbox)]]
    }

    /// The old thread's terminals being stopped, before a new conversation.
    static let cleaned = [S.expect("thread/backgroundTerminals/clean"), S.reply([:])]
    static let zooListed = [S.expect("mcpServerStatus/list"), S.reply(["data": [["name": "zoo", "runtimeStatus": "authenticationRequired"]]])]

    // MARK: Review and compaction

    @Test func reviewStartsWithTheChosenTarget() async throws {
        let harness = try await H.started(["codex/review"])
        #expect(try await harness.session.perform(.review(.baseBranch("main"))) == .done)
        #expect(harness.lastAsked?["method"] == "review/start")
        #expect(harness.lastAsked?["params"] == [
            "threadId": .string(H.thread), "target": ["type": "baseBranch", "branch": "main"], "delivery": "inline",
        ])
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        // The user asked for the review: its turn is theirs.
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: false)])
        #expect(harness.events.all.contains { $0.codexItem?.kind == .assistantText(text: "No issues found.") })
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func aReviewTargetIsCheckedBeforeItIsSent() async throws {
        let harness = try await H.started()
        let big = String(repeating: "r", count: CodexSession.maxReviewBytes + 1)
        let refused: [ReviewTarget] = [
            .baseBranch(""), .baseBranch("-D"), .baseBranch("--upload-pack=x"), .baseBranch("two words"), .baseBranch("rtl\u{202E}"),
            .baseBranch("esc\u{1B}[0m"), .baseBranch(String(repeating: "b", count: 300)), .commit(""), .commit("abc"), .commit("-abcdef0"),
            .commit("ghijklm"), .commit(String(repeating: "a", count: 65)), .commit("abcdef\u{301}0"), .custom(""), .custom(" \n"),
            .custom(big), .unknown,
        ]
        for target in refused {
            await #expect(throws: AgentFailure.refused("review target"), "\(target)") { _ = try await harness.session.perform(.review(target)) }
        }
        #expect(harness.wroteOnlyTheStart)
        for target: ReviewTarget in [.uncommitted, .baseBranch("feature/π-🙂"), .commit("ABCDEF0123"), .custom("look at the tests")] {
            #expect(CodexSession.isReviewable(target))
        }
    }

    /// A refused `review/start` starts nothing: the next turn that begins is not the user's.
    @Test func aRefusedReviewStartsNoTurnOfTheUsers() async throws {
        let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-9"]])
        let harness = try await H.started([], then: [S.expect("review/start"), S.error(-32_600, "no"), started, S.turnEnds("turn-9")])
        await #expect(throws: AgentFailure.refused("rpc error -32600")) { _ = try await harness.session.perform(.review(.uncommitted)) }
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: true)])
    }

    @Test func compactionRunsAsTheUsersTurn() async throws {
        let harness = try await H.started(["codex/compact"])
        #expect(try await harness.session.perform(.compact(instructions: nil)) == .done)
        #expect(harness.lastAsked?["params"] == ["threadId": .string(H.thread)])
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: false)])
        #expect(harness.events.notices.contains(.compacted(nil)))
    }

    @Test func compactionSaysThatCodexTakesNoInstructions() async throws {
        let harness = try await H.started([], then: [S.expect("thread/compact/start"), S.reply([:]), S.expect("thread/compact/start"), S.reply([:])])
        #expect(try await harness.session.perform(.compact(instructions: " \n")) == .done)
        #expect(
            try await harness.session.perform(.compact(instructions: "keep the API"))
                == .text("Codex compacts without instructions. The conversation is being compacted."))
        // The instructions are not sent in any form.
        #expect(!harness.transport.inner.writtenRaw.contains { String(decoding: $0, as: UTF8.self).contains("keep the API") })
    }

    /// A compaction that runs without a turn of its own must not make the next turn, which
    /// the agent starts, look like the user's.
    @Test func aCompactionWithoutATurnLeavesTheNextTurnTheAgents() async throws {
        let compacted = S.note("thread/compacted", ["threadId": .string(H.thread)])
        let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-9"]])
        let harness = try await H.started([], then: [S.expect("thread/compact/start"), S.reply([:]), compacted, started, S.turnEnds("turn-9")])
        _ = try await harness.session.perform(.compact(instructions: nil))
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: true)])
    }

    /// `review/start` carries no policy: Codex would run it with the last turn's. After a
    /// mode change that would be the old mode's, so the review waits for a message.
    @Test func aReviewIsRefusedWhileTheModeChangeHasNotReachedCodex() async throws {
        let harness = try await H.started([], then: S.turnStarts() + [S.turnEnds(), S.expect("review/start"), S.reply(["turn": ["id": "turn-r"]])])
        try await harness.session.apply(.mode(.plan))
        await #expect(throws: AgentFailure.refused("mode changed: send a message first")) { _ = try await harness.session.perform(.review(.uncommitted)) }
        #expect(harness.wroteOnlyTheStart)
        // A mode with the same policy changes nothing for Codex.
        try await harness.session.apply(.mode(.rules))
        try await harness.session.apply(.mode(.acceptEdits))
        try await harness.session.apply(.mode(.bypass))
        await #expect(throws: AgentFailure.refused("mode changed: send a message first")) { _ = try await harness.session.perform(.review(.uncommitted)) }
        // A message carries the new policy; after it the review may start.
        _ = try await harness.session.send(codexInput("go"))
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        #expect(try await harness.session.perform(.review(.uncommitted)) == .done)
    }

    /// A thread load names a sandbox and an approval policy, never a collaboration mode. A
    /// session started in plan mode has therefore not told Codex "plan" until its first message.
    @Test func aSessionStartedInPlanModeReviewsOnlyAfterAMessage() async throws {
        let harness = try await H.started([], then: S.turnStarts() + [S.turnEnds(), S.expect("review/start"), S.reply(["turn": ["id": "turn-r"]])], folderTrusted: false, mode: .plan)
        await #expect(throws: AgentFailure.refused("mode changed: send a message first")) { _ = try await harness.session.perform(.review(.uncommitted)) }
        _ = try await harness.session.send(codexInput("go"))
        #expect(harness.lastAsked?["params"]?["collaborationMode"]?["mode"] == "plan")
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        #expect(try await harness.session.perform(.review(.uncommitted)) == .done)
    }

    @Test func whatChangesTheThreadWaitsForTheTurnToEnd() async throws {
        let harness = try await H.started([], then: S.turnStarts())
        _ = try await harness.session.send(codexInput("go"))
        let commands: [SessionCommand] = [
            .compact(instructions: nil), .newConversation, .review(.uncommitted), .rewindConversation(itemId: "turn-1"), .fork(itemId: nil),
        ]
        for command in commands {
            await #expect(throws: AgentFailure.refused("turn running"), "\(command.name)") { _ = try await harness.session.perform(command) }
        }
        #expect(harness.methods.last == "turn/start")
    }

    // MARK: A new conversation

    @Test func aNewConversationIsANewThreadInTheSameProcess() async throws {
        let harness = try await H.started([], then: Self.cleaned + [S.expect("thread/start"), S.reply(Self.opened(Self.next))] + S.turnStarts())
        #expect(try await harness.session.perform(.newConversation) == .done)
        // The old thread's terminals are stopped first: nothing could stop them afterwards.
        #expect(harness.methods.suffix(2) == ["thread/backgroundTerminals/clean", "thread/start"])
        #expect(harness.written.dropLast().last?["params"] == ["threadId": .string(H.thread)])
        // The same policy as at the start: Codex keeps none across a load.
        #expect(harness.lastAsked?["params"] == [
            "cwd": .string(H.cwd), "sandbox": "workspace-write", "approvalPolicy": "on-request", "model": "gpt-6.2-astra",
            "config": ["model_reasoning_effort": "high"],
        ])
        await harness.events.wait { $0.filter { if case .ready = $0 { true } else { false } }.count == 2 }
        let ready = harness.events.all.compactMap { if case .ready(let ready) = $0 { ready.conversationId } else { nil } }
        #expect(ready == [H.thread, Self.next])
        _ = try await harness.session.send(codexInput("hello"))
        #expect(harness.lastAsked?["params"]?["threadId"] == .string(Self.next))
    }

    /// The old thread's terminals could not be stopped: the new conversation starts all the
    /// same, and the log counts it.
    @Test func aCleanThatFailsDoesNotStopTheNewConversation() async throws {
        let harness = try await H.started([], then: [
            S.expect("thread/backgroundTerminals/clean"), S.error(-32_603, "secret"), S.expect("thread/start"), S.reply(Self.opened(Self.next)),
        ])
        #expect(try await harness.session.perform(.newConversation) == .done)
        _ = await harness.session.stop()
        #expect(harness.log.lines.last?.contains("background-unclean=1") == true)
    }

    /// A compaction Codex did by itself during the user's turn changes nothing about whose turn it is.
    @Test func aCompactionNobodyAskedForLeavesTheTurnTheUsers() async throws {
        let compacted = S.note("thread/compacted", ["threadId": .string(H.thread), "turnId": "turn-1"])
        let harness = try await H.started([], then: S.turnStarts() + [compacted, S.turnEnds()])
        _ = try await harness.session.send(codexInput("go"))
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: false)])
    }

    @Test func aNewThreadWithAnotherSandboxThanAskedEndsTheSession() async throws {
        let harness = try await H.started([], then: Self.cleaned + [S.expect("thread/start"), S.reply(Self.opened(Self.next, sandbox: "dangerFullAccess"))])
        await #expect(throws: AgentFailure.handshakeFailed("unexpected sandbox")) { _ = try await harness.session.perform(.newConversation) }
        await harness.events.waitForEnd()
        await #expect(throws: AgentFailure.handshakeFailed("unexpected sandbox")) { _ = try await harness.session.send(codexInput("go")) }
        #expect(!harness.methods.contains("turn/start"))
    }

    @Test func aNewThreadThatCannotBeReadIsNotTheSessions() async throws {
        let harness = try await H.started([], then: Self.cleaned + [S.expect("thread/start"), S.reply(Self.opened("thr-2"))] + S.turnStarts())
        await #expect(throws: AgentFailure.refused("unreadable thread")) { _ = try await harness.session.perform(.newConversation) }
        _ = try await harness.session.send(codexInput("still here"))
        #expect(harness.lastAsked?["params"]?["threadId"] == .string(H.thread))
    }

    // MARK: Fork and rewind

    @Test func forkReturnsTheNewThread() async throws {
        let harness = try await H.started(["codex/fork"])
        #expect(try await harness.session.perform(.fork(itemId: "turn-3")) == .forked(conversationId: Self.fork))
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
        // The fork's own notifications are not this session's conversation.
        #expect(harness.events.all.filter { if case .ready = $0 { true } else { false } }.count == 1)
    }

    @Test func aForkOfTheWholeThreadNamesNoTurn() async throws {
        let harness = try await H.started([], then: [S.expect("thread/fork"), S.reply(Self.opened(Self.fork, sandbox: "readOnly"))])
        #expect(try await harness.session.perform(.fork(itemId: nil)) == .forked(conversationId: Self.fork))
        #expect(harness.lastAsked?["params"] == [
            "threadId": .string(H.thread), "excludeTurns": true, "sandbox": "read-only", "approvalPolicy": "on-request",
        ])
    }

    @Test func aForkThatNamesNoNewThreadIsRefused() async throws {
        for id in [H.thread, H.thread.uppercased(), "thr-2", "", "../../etc"] {
            let harness = try await H.started([], then: [S.expect("thread/fork"), S.reply(Self.opened(id))])
            await #expect(throws: AgentFailure.refused("unreadable thread"), "\(id)") { _ = try await harness.session.perform(.fork(itemId: nil)) }
        }
    }

    @Test func revertingSaysFilesStay() async throws {
        let harness = try await H.started(["codex/revert"])
        #expect(
            try await harness.session.perform(.rewindConversation(itemId: "turn-3"))
                == .text("The conversation was rewound. Files were not changed."))
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The client names a row; Codex is told the turn that row belongs to.
    @Test func aRowNamesItsTurn() async throws {
        let harness = try await H.started(["codex/turn"], then: [
            S.expect("thread/fork"), S.reply(Self.opened(Self.fork)), S.expect("thread/revert"), S.reply(["thread": ["id": .string(H.thread)]]),
        ])
        let id = UUID()
        _ = try await harness.session.send(codexInput("go", id: id))
        await harness.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty }
        _ = try await harness.session.perform(.fork(itemId: "msg-1"))
        #expect(harness.lastAsked?["params"]?["lastTurnId"] == "turn-1")
        // The user's own message is known by the id the client gave it.
        _ = try await harness.session.perform(.rewindConversation(itemId: id.uuidString.lowercased()))
        #expect(harness.lastAsked?["params"] == ["threadId": .string(H.thread), "beforeTurnId": "turn-1"])
    }

    @Test func anIdThatIsNotAnIdIsNeverSent() async throws {
        let harness = try await H.started()
        for id in ["", "../x", "a b", "octopod-notice-1", "🙂", "e\u{301}", "a\u{1B}[0m", String(repeating: "i", count: 129)] {
            await #expect(throws: AgentFailure.refused("id"), "\(id)") { _ = try await harness.session.perform(.rewindConversation(itemId: id)) }
            await #expect(throws: AgentFailure.refused("id"), "\(id)") { _ = try await harness.session.perform(.fork(itemId: id)) }
            await #expect(throws: AgentFailure.refused("id"), "\(id)") { _ = try await harness.session.perform(.stopTask(id: id)) }
            await #expect(throws: AgentFailure.refused("id"), "\(id)") { _ = try await harness.session.perform(.queueDelete(id: id)) }
        }
        #expect(harness.wroteOnlyTheStart)
    }

    @Test func rewindingFilesIsNotACodexFunction() async throws {
        let session = try await H.started().session
        await #expect(throws: AgentFailure.unsupported("rewindFiles")) {
            _ = try await session.perform(.rewindFiles(itemId: "t", dryRun: true))
        }
    }

    @Test func whatCodexHasNoRequestForSaysSoAndWritesNothing() async throws {
        let harness = try await H.started()
        let none: [SessionCommand] = [
            .rewindFiles(itemId: "t", dryRun: false), .mcpToggle(server: "zoo", enabled: false), .context, .permissionRules,
            .taskOutput(id: "proc-1"), .reloadPlugins, .addDirectory(path: "/tmp/extra"), .export, .unknown,
        ]
        for command in none {
            await #expect(throws: AgentFailure.unsupported(command.name.rawValue)) { _ = try await harness.session.perform(command) }
        }
        #expect(harness.wroteOnlyTheStart)
        // Every command is either answered or named as unsupported: none is forgotten.
        #expect(Set(none.map(\.name)).isSubset(of: Set(SessionCommand.Name.allCases + [.unknown])))
    }

    // MARK: MCP

    @Test func mcpServersAreListedAndReloaded() async throws {
        let harness = try await H.started(["codex/mcp"])
        let zoo = McpServerInfo(name: "zoo", state: .connected, toolCount: 2)
        let repl = McpServerInfo(name: "node_repl", state: .connected, toolCount: 1)
        let remote = McpServerInfo(name: "example-remote", state: .needsAuth, toolCount: 0)
        #expect(try await harness.session.perform(.mcpList) == .mcp([zoo, repl, remote]))
        #expect(await harness.events.wait { $0.contains(.mcp([zoo, repl, remote])) })
        // Codex reconnects no single server: all are reloaded, and the list is read again.
        #expect(try await harness.session.perform(.mcpReconnect(server: "zoo")) == .mcp([zoo, repl]))
        #expect(harness.methods.suffix(3) == ["mcpServerStatus/list", "config/mcpServer/reload", "mcpServerStatus/list"])
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// An answer without a list is not "no servers": the command fails and what was known stays.
    @Test func aServerListThatCannotBeReadIsRefusedAndTheKnownServersStay() async throws {
        let harness = try await H.started([], then: Self.zooListed + [
            S.expect("mcpServerStatus/list"), S.reply(["data": "text"]), S.expect("mcpServerStatus/list"), S.reply([:]),
            S.expect("mcpServer/oauth/login"), S.reply(["authorizationUrl": "https://auth.example/x"]),
        ])
        let zoo = McpServerInfo(name: "zoo", state: .needsAuth, toolCount: nil)
        #expect(try await harness.session.perform(.mcpList) == .mcp([zoo]))
        for _ in 0..<2 {
            await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await harness.session.perform(.mcpList) }
        }
        // `zoo` is still a server of the session.
        #expect(try await harness.session.perform(.mcpLogin(server: "zoo")) == .openURL("https://auth.example/x"))
        _ = await harness.session.stop()
        #expect(harness.events.all.filter { if case .mcp = $0 { true } else { false } } == [.mcp([zoo])])
        #expect(harness.log.lines.last?.contains("unreadable-answer=2") == true)
    }

    /// Only the first page is read. When Codex names a next one, the servers known before
    /// and not on this page are kept, and the log counts it.
    @Test func aFirstPageOfServersDoesNotDropTheOthers() async throws {
        let harness = try await H.started([], then: Self.zooListed + [
            S.expect("mcpServerStatus/list"), S.reply(["data": [["name": "node_repl", "runtimeStatus": "connected", "tools": [:]]], "nextCursor": "page-2"]),
            S.expect("mcpServerStatus/list"), S.reply(["data": [["name": "node_repl", "runtimeStatus": "connected", "tools": [:]]], "nextCursor": .null]),
        ])
        let zoo = McpServerInfo(name: "zoo", state: .needsAuth, toolCount: nil)
        let repl = McpServerInfo(name: "node_repl", state: .connected, toolCount: 0)
        _ = try await harness.session.perform(.mcpList)
        #expect(try await harness.session.perform(.mcpList) == .mcp([repl, zoo]))
        // A whole list replaces the set.
        #expect(try await harness.session.perform(.mcpList) == .mcp([repl]))
        _ = await harness.session.stop()
        #expect(harness.log.lines.last?.contains("mcp-more-pages=1") == true)
    }

    @Test func mcpLoginHandsBackAUrl() async throws {
        let harness = try await H.started(["codex/mcp-login"])
        _ = try await harness.session.perform(.mcpList)
        #expect(
            try await harness.session.perform(.mcpLogin(server: "zoo"))
                == .openURL("https://auth.example/authorize?client_id=octopod&state=abc"))
        // When Codex says the sign-in completed, the servers are read again.
        #expect(await codexEventually { harness.methods.last == "mcpServerStatus/list" && harness.methods.count == H.trustedStartLines + 3 })
        #expect(await harness.events.wait { $0.contains(.mcp([McpServerInfo(name: "zoo", state: .connected, toolCount: 2)])) })
    }

    @Test func aSignInAddressThatIsNotPlainHttpsIsNotHandedOn() async throws {
        let bad = ["http://auth.example/x", "javascript:alert(1)", "file:///etc/passwd", "https://user:pw@auth.example/", "https:///nohost", ""]
        for url in bad {
            let harness = try await H.started([], then: Self.zooListed + [S.expect("mcpServer/oauth/login"), S.reply(["authorizationUrl": .string(url)])])
            _ = try await harness.session.perform(.mcpList)
            await #expect(throws: AgentFailure.refused("login url"), "\(url)") { _ = try await harness.session.perform(.mcpLogin(server: "zoo")) }
        }
    }

    /// A server is named to Codex only when Codex listed it, under the name it gave.
    @Test func onlyAListedServerIsReloadedOrSignedInTo() async throws {
        let harness = try await H.started([], then: Self.zooListed)
        _ = try await harness.session.perform(.mcpList)
        for name in ["", "rtl\u{202E}", "esc\u{1B}[0m", "two\nlines", String(repeating: "s", count: 200)] {
            await #expect(throws: AgentFailure.refused("server name")) { _ = try await harness.session.perform(.mcpLogin(server: name)) }
            await #expect(throws: AgentFailure.refused("server name")) { _ = try await harness.session.perform(.mcpReconnect(server: name)) }
        }
        for name in ["other", "Zoo", "zoo ", "-zoo", "../zoo"] {
            await #expect(throws: AgentFailure.refused("unknown server"), "\(name)") { _ = try await harness.session.perform(.mcpLogin(server: name)) }
            await #expect(throws: AgentFailure.refused("unknown server"), "\(name)") { _ = try await harness.session.perform(.mcpReconnect(server: name)) }
        }
        #expect(harness.methods.count == H.trustedStartLines + 1)
    }

    // MARK: Usage, status, hooks, instructions

    @Test func usageReadsTheLimitsAgain() async throws {
        let reply: JSONValue = ["rateLimits": [
            "primary": ["usedPercent": 41, "windowDurationMins": 300, "resetsAt": 1_800_003_600],
            "secondary": ["usedPercent": 100, "windowDurationMins": 10_080],
        ]]
        let harness = try await H.started([], then: [S.expect("account/rateLimits/read"), S.reply(reply)])
        #expect(try await harness.session.perform(.usage) == .table(title: "Usage", rows: [
            ["5-hour limit", "41% used, resets 2027-01-15T09:00:00Z"], ["7-day limit", "100% used"], ["Status", "A limit is used up"],
        ]))
        await harness.events.wait { $0.filter { if case .limits = $0 { true } else { false } }.count == 2 }
        let limits = harness.events.all.compactMap { if case .limits(let limits) = $0 { limits } else { nil } }
        #expect(limits.last?.rejected == true)
        #expect(limits.last?.windows.map(\.usedPercent) == [41, 100])
    }

    /// An answer without a snapshot is not "no limits": the command fails, and nothing is told.
    @Test func usageThatCannotBeReadIsRefusedAndTheLimitsStay() async throws {
        let answers: [JSONValue] = [[:], ["rateLimits": .null], ["rateLimits": "text"], ["rateLimits": [1, 2]]]
        let more = answers.flatMap { [S.expect("account/rateLimits/read"), S.reply($0)] }
        let harness = try await H.started([], then: more + [S.expect("account/rateLimits/read"), S.reply(["rateLimits": [:]])])
        for _ in answers {
            await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await harness.session.perform(.usage) }
        }
        // A snapshot that names no window keeps the windows of the last one, as an update does.
        #expect(try await harness.session.perform(.usage) == .table(title: "Usage", rows: [
            ["5-hour limit", "12% used, resets 2027-01-15T09:00:00Z"], ["7-day limit", "40% used, resets 2027-01-22T06:40:00Z"],
        ]))
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        // The limits of the start, and those of the one answer that could be read.
        #expect(harness.events.all.filter { if case .limits = $0 { true } else { false } }.count == 2)
    }

    /// In a session that never had limits, a snapshot that names nothing says nothing.
    @Test func usageWithoutAnyWindowIsUnreadable() async throws {
        let (session, transport, _, _) = try await CodexHandTransport.started()
        transport.onWrite { [transport] line in
            if line["method"] == "account/rateLimits/read" { transport.feed(["id": line["id"] ?? .null, "result": ["rateLimits": [:]]]) }
            return nil
        }
        transport.silence()
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await session.perform(.usage) }
        _ = await session.stop()
    }

    @Test func statusShowsWhatTheSessionRunsWith() async throws {
        let account: JSONValue = ["account": ["type": "chatgpt", "email": "<redacted>", "planType": "prolite"]]
        let trusted = try await H.started([], then: [S.expect("account/read"), S.reply(account)])
        #expect(try await trusted.session.perform(.status) == .table(title: "Status", rows: [
            ["Conversation", H.thread], ["Mode", "rules"], ["Model", "gpt-6.2-astra"], ["Effort", "high"], ["Folder", "trusted"],
            ["Plan", "prolite"],
        ]))
        // A plan that is not a plain word, or a read that fails, leaves the row out.
        for answer in [S.reply(["account": ["planType": "pro; rm -rf"]]), S.error(-32_603, "secret")] {
            let untrusted = try await H.started([], then: [S.expect("account/read"), answer], folderTrusted: false, mode: .plan)
            #expect(try await untrusted.session.perform(.status) == .table(title: "Status", rows: [
                ["Conversation", H.thread], ["Mode", "plan"], ["Model", "gpt-6.2-astra"], ["Effort", "high"],
                ["Folder", "read-only: Codex does not trust this folder"],
            ]))
        }
    }

    @Test func hooksAreListedWithNothingHidden() async throws {
        let hooks: JSONValue = ["data": [["cwd": .string(H.cwd), "hooks": [
            ["eventName": "preToolUse", "matcher": "Bash\u{202E}", "handlerType": "command", "command": "/bin/echo \u{1B}[31mhi", "source": "user",
             "trustStatus": "trusted", "enabled": true],
            ["eventName": "stop", "matcher": .null, "handlerType": "mcpTool", "server": "zoo", "tool": "feed", "source": "project",
             "trustStatus": "untrusted", "enabled": false],
            ["eventName": "sessionStart", "handlerType": "prompt", "source": "somewhere-new", "trustStatus": 7],
            ["eventName": "madeUp", "handlerType": "command", "command": "x"], ["handlerType": "command"], "text",
        ], "warnings": [], "errors": []], "text"]]
        let harness = try await H.started([], then: [S.expect("hooks/list"), S.reply(hooks), S.expect("hooks/list"), S.reply(["hooks": []])])
        #expect(try await harness.session.perform(.hooks) == .table(title: "Hooks", rows: [
            ["preToolUse", "Bash\\u{202E}", "command: /bin/echo ␛[31mhi", "user", "trusted", "on"],
            ["stop", "", "mcpTool: zoo feed", "project", "untrusted", "off"],
            ["sessionStart", "", "prompt", "unknown", "unknown", "on"],
            // A hook that runs is never left out because Octopod does not know its event.
            ["unknown", "", "command: x", "unknown", "unknown", "on"], ["unknown", "", "command", "unknown", "unknown", "on"],
        ]))
        #expect(harness.lastAsked?["params"] == ["cwds": [.string(H.cwd)]])
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await harness.session.perform(.hooks) }
    }

    @Test func theInstructionFilesAreThoseCodexLoaded() async throws {
        let sources: JSONValue = ["/tmp/octopod-scripted/AGENTS.md", "relative/AGENTS.md", "/tmp/rtl\u{202E}.md", 7, "/tmp/octopod-scripted/AGENTS.md"]
        let steps = Array(AgentScript.fixture("codex/handshake").steps.prefix(9)) + [
            S.reply(["thread": ["id": .string(H.thread)], "model": "gpt-6.2-astra", "sandbox": ["type": "readOnly"], "instructionSources": sources]),
        ] + AgentScript.fixture("codex/handshake-reads").steps
        let harness = H.make([], then: steps, folderTrusted: false)
        try await harness.session.start()
        #expect(try await harness.session.perform(.memoryFiles) == .table(title: "Instruction files", rows: [["/tmp/octopod-scripted/AGENTS.md"]]))
        #expect(harness.methods.count == H.untrustedStartLines)
    }

    // MARK: Goal and memory

    @Test func theGoalIsShownSetAndCleared() async throws {
        let goal: JSONValue = ["goal": ["threadId": .string(H.thread), "objective": "ship \u{1B}[31mit", "status": "active"]]
        let harness = try await H.started([], then: [
            S.expect("thread/goal/get"), S.reply(goal), S.expect("thread/goal/get"), S.reply(["goal": .null]),
            S.expect("thread/goal/get"), S.reply(["goal": ["objective": "x", "status": "brand-new"]]),
            S.expect("thread/goal/set"), S.reply(goal), S.expect("thread/goal/clear"), S.reply(["cleared": true]),
            S.expect("thread/goal/get"), S.reply([:]),
        ])
        #expect(try await harness.session.perform(.goal(nil)) == .text("ship it\n(active)"))
        #expect(try await harness.session.perform(.goal(nil)) == .text("No goal is set."))
        #expect(try await harness.session.perform(.goal(nil)) == .text("x\n(unknown)"))
        #expect(try await harness.session.perform(.goal("ship it")) == .done)
        #expect(harness.lastAsked?["params"] == ["threadId": .string(H.thread), "objective": "ship it"])
        #expect(try await harness.session.perform(.goal(" \n")) == .done)
        #expect(harness.methods.last == "thread/goal/clear")
        let big = String(repeating: "g", count: CodexReplies.maxGoalBytes + 1)
        await #expect(throws: AgentFailure.refused("goal size")) { _ = try await harness.session.perform(.goal(big)) }
        #expect(harness.methods.last == "thread/goal/clear")
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await harness.session.perform(.goal(nil)) }
    }

    @Test func memoryIsSwitchedForTheThread() async throws {
        let harness = try await H.started([], then: [
            S.expect("thread/memoryMode/set"), S.reply([:]), S.expect("thread/memoryMode/set"), S.reply([:]),
        ])
        #expect(try await harness.session.perform(.memoryMode(true)) == .done)
        #expect(harness.lastAsked?["params"] == ["threadId": .string(H.thread), "mode": "enabled"])
        #expect(try await harness.session.perform(.memoryMode(false)) == .done)
        #expect(harness.lastAsked?["params"]?["mode"] == "disabled")
    }

    // MARK: Background terminals

    @Test func stoppingAndCleaningReadTheTerminalsAgain() async throws {
        let harness = try await H.started(["codex/background"])
        #expect(try await harness.session.perform(.stopTask(id: "proc-1")) == .done)
        let left = AgentEvent.background([BackgroundTaskInfo(id: "proc-2", kind: .shell, summary: "npm run dev", startedAt: CodexMapping.t0)])
        #expect(await harness.events.wait { $0.contains(left) })
        #expect(try await harness.session.perform(.cleanBackground) == .done)
        #expect(await harness.events.wait { $0.last == .background([]) })
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The terminals are a level: a list that did not change is not told again, however
    /// much later it is read (each terminal keeps the date the host first saw it).
    @Test func anUnchangedListOfTerminalsIsNotToldAgain() async throws {
        let one: JSONValue = ["data": [["processId": "proc-1", "command": "sleep 60"]]]
        let harness = try await H.started([], then: [
            S.expect("thread/backgroundTerminals/clean"), S.reply([:]), S.expect("thread/backgroundTerminals/list"), S.reply(one),
            S.expect("thread/backgroundTerminals/clean"), S.reply([:]), S.expect("thread/backgroundTerminals/list"), S.reply(one),
        ])
        _ = try await harness.session.perform(.cleanBackground)
        harness.clock.advance(by: 30)
        _ = try await harness.session.perform(.cleanBackground)
        #expect(harness.methods.filter { $0 == "thread/backgroundTerminals/list" }.count == 2)
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        #expect(harness.events.all.filter { if case .background = $0 { true } else { false } }.count == 1)
    }

    /// U12: a terminal is dated when the host first saw it; one seen later is dated later.
    @Test(.timeLimit(.minutes(1))) func eachTerminalKeepsTheTimeTheHostFirstSawIt() async throws {
        let one: JSONValue = ["data": [["processId": "proc-1", "command": "sleep 60"]]]
        let two: JSONValue = ["data": [["processId": "proc-1", "command": "sleep 60"], ["processId": "proc-2", "command": "npm run dev"]]]
        let harness = try await H.started([], then: [
            S.expect("thread/backgroundTerminals/clean"), S.reply([:]), S.expect("thread/backgroundTerminals/list"), S.reply(one),
            S.expect("thread/backgroundTerminals/clean"), S.reply([:]), S.expect("thread/backgroundTerminals/list"), S.reply(two),
        ])
        _ = try await harness.session.perform(.cleanBackground)
        harness.clock.advance(by: 30)
        _ = try await harness.session.perform(.cleanBackground)
        let later = AgentEvent.background([
            BackgroundTaskInfo(id: "proc-1", kind: .shell, summary: "sleep 60", startedAt: CodexMapping.t0),
            BackgroundTaskInfo(id: "proc-2", kind: .shell, summary: "npm run dev", startedAt: CodexMapping.t0 + 30),
        ])
        #expect(await harness.events.wait { $0.last == later })
    }

    @Test func aTerminalThatWasNotRunningIsNotReportedAsStopped() async throws {
        let harness = try await H.started([], then: [
            S.expect("thread/backgroundTerminals/terminate"), S.reply(["terminated": false]),
            S.expect("thread/backgroundTerminals/list"), S.error(-32_603, "secret"),
        ])
        await #expect(throws: AgentFailure.refused("not running")) { _ = try await harness.session.perform(.stopTask(id: "proc-9")) }
        // A list that could not be read changes nothing that was told.
        #expect(!harness.events.all.contains { if case .background = $0 { true } else { false } })
    }

    /// The terminals that were told stay told when the list comes back unreadable.
    @Test func anUnreadableListOfTerminalsKeepsTheOldOne() async throws {
        let one: JSONValue = ["data": [["processId": "proc-1", "command": "sleep 60"]]]
        let harness = try await H.started([], then: [
            S.expect("thread/backgroundTerminals/clean"), S.reply([:]), S.expect("thread/backgroundTerminals/list"), S.reply(one),
            S.expect("thread/backgroundTerminals/clean"), S.reply([:]), S.expect("thread/backgroundTerminals/list"), S.reply(["data": "text"]),
        ] + Self.cleaned + [S.expect("thread/start"), S.reply(Self.opened(Self.next))])
        _ = try await harness.session.perform(.cleanBackground)
        // The clean itself was done: the command succeeds, and the stale list is counted.
        #expect(try await harness.session.perform(.cleanBackground) == .done)
        let listed = AgentEvent.background([BackgroundTaskInfo(id: "proc-1", kind: .shell, summary: "sleep 60", startedAt: CodexMapping.t0)])
        // A new conversation stops them and says none is left.
        _ = try await harness.session.perform(.newConversation)
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        #expect(harness.events.all.filter { if case .background = $0 { true } else { false } } == [listed, .background([])])
        #expect(harness.log.lines.last?.contains("reread-failed=1") == true)
        #expect(harness.log.lines.last?.contains("unreadable-answer=1") == true)
    }

    /// A command may leave a terminal running: after such a turn the list is read, and again
    /// after every turn while one is known to run.
    @Test func afterATurnThatRanACommandTheTerminalsAreRead() async throws {
        let command = S.note("item/completed", ["item": CodexMapping.command("exec-1", status: "completed"), "threadId": .string(H.thread), "turnId": "turn-1"])
        let running: JSONValue = ["data": [["itemId": "exec-1", "processId": "proc-1", "command": "/bin/zsh -lc 'sleep 60'"]]]
        let harness = try await H.started([], then: S.turnStarts() + [
            command, S.turnEnds(), S.expect("thread/backgroundTerminals/list"), S.reply(running),
        ] + S.turnStarts("turn-2") + [S.turnEnds("turn-2"), S.expect("thread/backgroundTerminals/list"), S.reply(["data": []])]
            + S.turnStarts("turn-3") + [S.turnEnds("turn-3")])
        _ = try await harness.session.send(codexInput("go"))
        let listed = AgentEvent.background([BackgroundTaskInfo(id: "proc-1", kind: .shell, summary: "sleep 60", startedAt: CodexMapping.t0)])
        #expect(await harness.events.wait { $0.contains(listed) })
        _ = try await harness.session.send(codexInput("again"))
        #expect(await harness.events.wait { $0.contains(.background([])) })
        // Nothing runs and the turn ran no command: nothing is read.
        _ = try await harness.session.send(codexInput("once more"))
        #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 3 })
        #expect(harness.methods.filter { $0 == "thread/backgroundTerminals/list" }.count == 2)
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The turn ends because the process died: nothing is asked of a process that is gone.
    @Test func afterTheProcessDiedNothingIsReadAgain() async throws {
        let command = S.note("item/completed", ["item": CodexMapping.command("exec-1", status: "completed"), "threadId": .string(H.thread), "turnId": "turn-1"])
        let harness = try await H.started([], then: S.turnStarts() + [command, .exit(1, stderr: "")])
        _ = try await harness.session.send(codexInput("go"))
        await harness.events.waitForEnd()
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .interrupted, startedByAgent: false)])
        #expect(harness.methods.last == "turn/start")
    }
}

extension AgentEvent {
    var codexTurnEnd: TurnEnd? {
        guard case .turnEnded(let end) = self else { return nil }
        return end
    }
}
