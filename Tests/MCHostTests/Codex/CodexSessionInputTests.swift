import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: what a message becomes on the wire (`/init`, skills, mentions), the thread's queue,
/// the file search, and the lists the session keeps current.
@Suite(.timeLimit(.minutes(2))) struct CodexSessionInputTests {
    typealias H = CodexHarness
    typealias S = CodexStep

    static let skillPath = "/tmp/octopod-scripted/codex-home/skills/example-skill/SKILL.md"

    private func input(_ harness: H) -> JSONValue? {
        harness.written.last?["params"]?["input"]
    }

    // MARK: Text that is a command

    @Test func initIsSentAsCodexsOwnPrompt() async throws {
        let harness = try await H.started([], then: S.turnStarts())
        #expect(try await harness.session.send(codexInput(" /init\n")) == .startedTurn)
        #expect(input(harness) == [["type": "text", "text": .string(CodexParity.initPrompt), "text_elements": []]])
    }

    @Test func aTypedSkillIsNamedAndCarriedAsASkill() async throws {
        let harness = try await H.started([], then: S.turnStarts() + [S.expect("turn/steer"), S.reply(["turnId": "turn-1"])])
        // The same skill as a mention is carried once.
        let mention = Mention(kind: .skill, name: "example-skill", path: "/etc/passwd")
        _ = try await harness.session.send(codexInput("/example-skill tidy the tests", mentions: [mention]))
        #expect(input(harness) == [
            ["type": "text", "text": "$example-skill tidy the tests", "text_elements": []],
            ["type": "skill", "name": "example-skill", "path": .string(Self.skillPath)],
        ])
        // A mention alone carries the skill too, with the path Codex gave, never the client's.
        _ = try await harness.session.send(codexInput("use it", mentions: [mention, mention]))
        #expect(input(harness) == [
            ["type": "text", "text": "use it", "text_elements": []], ["type": "skill", "name": "example-skill", "path": .string(Self.skillPath)],
        ])
    }

    @Test func textThatIsNoCommandOfCodexIsSentAsTyped() async throws {
        let texts = [
            "say /init", "/disabled-skill go", "/unknown go", "/ example-skill", "/example-skillx", "/Model", "review the diff",
            "/" + String(repeating: "n", count: 200), "$example-skill", "/", "a/model",
        ]
        let steps = S.turnStarts() + texts.dropFirst().flatMap { _ in [S.expect("turn/steer"), S.reply(["turnId": "turn-1"])] }
        let harness = try await H.started([], then: steps)
        for text in texts {
            _ = try await harness.session.send(codexInput(text))
            #expect(input(harness) == [["type": "text", "text": .string(text), "text_elements": []]], "\(text.prefix(20))")
        }
    }

    /// app-server reads no slash command: typed as a message, a built-in would only reach
    /// the model as text, and would go round the palette's presence check. Every built-in
    /// Octopod knows is refused before anything is written, whatever follows it.
    @Test func aTypedBuiltInIsRefusedBeforeAnythingIsWritten() async throws {
        let harness = try await H.started()
        for name in CodexParity.names.sorted() where name != "init" {
            for text in ["/\(name)", "  /\(name) with words", "/\(name)\nmore"] {
                await #expect(throws: AgentFailure.refused("Use the command palette for /\(name)"), "\(text)") {
                    _ = try await harness.session.send(codexInput(text))
                }
            }
        }
        // `/init` is Codex's own prompt only as the whole message.
        await #expect(throws: AgentFailure.refused("Use the command palette for /init")) { _ = try await harness.session.send(codexInput("/init now")) }
        await #expect(throws: AgentFailure.refused("Use the command palette for /mcp")) {
            _ = try await harness.session.send(codexInput("/mcp login zoo", queue: true))
        }
        #expect(CodexParity.names.isSuperset(of: ["model", "mcp", "memories", "logout", "theme", "copy", "diff", "clear", "title", "stop"]))
        #expect(harness.wroteOnlyTheStart)
    }

    @Test func aTypedNameIsReadOnlyAsFarAsANameGoes() {
        #expect(CodexSession.typedName("/tidy the tests") == "tidy")
        #expect(CodexSession.typedName("  \n/tidy") == "tidy")
        #expect(CodexSession.typedName("/🙂 go") == "🙂")
        #expect(CodexSession.typedName("tidy") == nil); #expect(CodexSession.typedName("") == nil)
        #expect(CodexSession.typedName("/") == nil); #expect(CodexSession.typedName("/ tidy") == nil)
        #expect(CodexSession.typedName("/" + String(repeating: "n", count: CodexCatalog.maxNameBytes)) != nil)
        #expect(CodexSession.typedName("/" + String(repeating: "n", count: CodexCatalog.maxNameBytes + 1)) == nil)
        #expect(CodexSession.isInit(" /init\n")); #expect(!CodexSession.isInit("/init now")); #expect(!CodexSession.isInit("init"))
        let skill = CodexCatalog.Skill(name: "tidy", summary: "", path: nil)
        #expect(CodexSession.text(" /tidy up", skill: skill) == "$tidy up")
        #expect(CodexSession.text("", skill: nil) == nil)
    }

    /// A skill Codex listed without a usable file is still named in the text.
    @Test func aSkillWithoutAFileRidesInTheText() async throws {
        let skills: JSONValue = ["data": [["cwd": .string(H.cwd), "skills": [["name": "loose", "path": "not/absolute"]]]]]
        let steps = Array(AgentScript.fixture("codex/handshake-reads").steps.dropLast()) + [S.reply(skills)] + S.turnStarts()
        let harness = H.make(["codex/handshake-trusted"], then: steps)
        try await harness.session.start()
        _ = try await harness.session.send(codexInput("/loose go", mentions: [Mention(kind: .skill, name: "loose", path: nil)]))
        #expect(input(harness) == [["type": "text", "text": "$loose go", "text_elements": []]])
        #expect(await harness.events.wait { $0.contains(.notice(.warning(CodexSession.mentionsAsTextWarning))) })
    }

    @Test func aFileMentionIsAPathUnderTheWorkingDirectory() async throws {
        let harness = try await H.started([], then: S.turnStarts())
        for path in ["/etc/passwd", "../secret", "a/../../b", "a//b", "./a", "a/", "~/x", "a\u{202E}", "a\u{1B}[0m", ""] {
            let file = Mention(kind: .file, name: "f", path: path)
            await #expect(throws: AgentFailure.refused("mention path"), "\(path)") { _ = try await harness.session.send(codexInput("look", mentions: [file])) }
        }
        await #expect(throws: AgentFailure.refused("mention path")) {
            _ = try await harness.session.send(codexInput("look", mentions: [Mention(kind: .file, name: "f", path: nil)]))
        }
        for name in ["", "rtl\u{202E}", "esc\u{1B}[0m"] {
            let file = Mention(kind: .file, name: name, path: "a.txt")
            await #expect(throws: AgentFailure.refused("mention name")) { _ = try await harness.session.send(codexInput("look", mentions: [file])) }
        }
        #expect(!harness.methods.contains("turn/start"))
        // A file alone is a message.
        _ = try await harness.session.send(codexInput("", mentions: [Mention(kind: .file, name: "-n 🙂.txt", path: "docs/-n 🙂.txt")]))
        #expect(input(harness) == [["type": "mention", "name": "-n 🙂.txt", "path": .string(H.cwd + "/docs/-n 🙂.txt")]])
    }

    /// What the check of a message's files says decides whether the message is sent.
    @Test func aFileTheCheckRefusesRefusesTheMessage() async throws {
        let image = Mention(kind: .image, name: "shot", path: "shot.png")
        let file = Mention(kind: .file, name: "main", path: "main.swift")
        let answers: [(CodexFiles, String)] = [
            (CodexFiles(mentions: { _, _ in .failure(.tooLarge) }), "image too large"),
            (CodexFiles(mentions: { _, _ in .failure(.unreadable) }), "mention unreadable"),
            (CodexFiles(mentions: { _, _ in .failure(.path) }), "mention path"),
            // A check that answers for another number of files than it was asked about is not believed.
            (CodexFiles(mentions: { _, _ in .success(["/tmp/octopod-scripted/shot.png"]) }), "mention unreadable"),
        ]
        for (files, reason) in answers {
            let harness = try await H.started(files: files)
            await #expect(throws: AgentFailure.refused(reason)) { _ = try await harness.session.send(codexInput("look", mentions: [image, file])) }
            #expect(harness.wroteOnlyTheStart)
        }
    }

    /// The check reads the disk, which can hang (a dead network mount): it runs off the
    /// session and is given `writeTimeout`, after which the message is refused.
    @Test func aCheckThatNeverReturnsRefusesTheMessageAndDoesNotHoldTheSession() async throws {
        let gate = DispatchSemaphore(value: 0)
        let files = CodexFiles(mentions: { _, _ in
            gate.wait()
            return .success([])
        })
        let harness = try await H.started([], then: S.turnStarts(), writeTimeout: .milliseconds(60), files: files)
        let image = Mention(kind: .image, name: "shot", path: "shot.png")
        await #expect(throws: AgentFailure.refused("mention unreadable")) { _ = try await harness.session.send(codexInput("look", mentions: [image])) }
        // The session still answers: a message without files goes out.
        #expect(try await harness.session.send(codexInput("plain")) == .startedTurn)
        gate.signal()
    }

    /// The path that is sent is the one the check opened.
    @Test func thePathThatWasCheckedIsThePathThatIsSent() async throws {
        let files = CodexFiles(mentions: { mentions, _ in .success(mentions.map { "/real/root/" + ($0.path ?? "") }) })
        let harness = try await H.started([], then: S.turnStarts(), files: files)
        let mentions = [Mention(kind: .file, name: "main", path: "main.swift"), Mention(kind: .image, name: "shot", path: "shot.png")]
        _ = try await harness.session.send(codexInput("look", mentions: mentions))
        #expect(input(harness) == [
            ["type": "text", "text": "look", "text_elements": []], ["type": "mention", "name": "main", "path": "/real/root/main.swift"],
            ["type": "localImage", "path": "/real/root/shot.png"],
        ])
    }

    // MARK: The queue

    @Test func queueingAddsToTheThreadsQueue() async throws {
        let harness = try await H.started(["codex/queue"])
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        let id = UUID()
        #expect(try await harness.session.send(codexInput("later", queue: true, id: id)) == .queued)
        #expect(harness.written.last?["method"] == "thread/queue/add")
        #expect(harness.written.last?["params"]?["clientUserMessageId"] == .string(id.uuidString.lowercased()))
        #expect(await harness.events.wait { $0.contains(.inputState(clientId: id, .queued)) })
        #expect(try await harness.session.perform(.queueList) == .table(title: "Queued messages", rows: [["queued-1", "later"]]))
        // Taking it back deletes the entry and says the message was dropped.
        try await harness.session.cancelInput(id)
        #expect(harness.written.last?["params"] == ["threadId": .string(H.thread), "queuedSubmissionId": "queued-1"])
        #expect(await harness.events.wait { $0.contains(.inputState(clientId: id, .dropped)) })
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await harness.session.cancelInput(id) }
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func aQueuedMessageStartsATurnWhenNoneRuns() async throws {
        let harness = try await H.started([], then: S.turnStarts())
        #expect(try await harness.session.send(codexInput("now", queue: true)) == .startedTurn)
        #expect(harness.methods.last == "turn/start")
    }

    private func queued(_ id: UUID, then more: [AgentScript.Step]) async throws -> H {
        let entry: JSONValue = ["queuedSubmission": ["id": "queued-7", "input": [], "clientUserMessageId": .string(id.uuidString.lowercased())]]
        let harness = try await H.started([], then: S.turnStarts() + [S.expect("thread/queue/add"), S.reply(entry)] + more)
        _ = try await harness.session.send(codexInput("go"))
        #expect(try await harness.session.send(codexInput("later", queue: true, id: id)) == .queued)
        return harness
    }

    /// The turn Codex starts with a queued message is the user's, not the agent's.
    @Test func aTurnStartedFromTheQueueIsTheUsers() async throws {
        let id = UUID()
        let taken = S.note("item/completed", [
            "item": ["type": "userMessage", "id": "item-9", "clientId": .string(id.uuidString.lowercased()), "content": [["type": "text", "text": "later"]]],
            "threadId": .string(H.thread), "turnId": "turn-2",
        ])
        let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-2"]])
        let harness = try await queued(id, then: [S.turnEnds(), started, taken, S.turnEnds("turn-2"), started2, S.turnEnds("turn-3")])
        #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 3 })
        // The first is the message that was sent, the second the queued one; the third the agent began.
        #expect(harness.events.turnEnds.map(\.startedByAgent) == [false, false, true])
    }

    private var started2: AgentScript.Step {
        S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-3"]])
    }

    /// An entry Codex never reports as taken (it was deleted elsewhere) is forgotten once
    /// the turns it could have started have ended.
    @Test func aQueuedEntryThatIsNeverTakenIsForgotten() async throws {
        let id = UUID()
        let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-2"]])
        let harness = try await queued(id, then: [S.turnEnds(), started, S.turnEnds("turn-2")])
        #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 2 })
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await harness.session.cancelInput(id) }
        #expect(harness.methods.last == "thread/queue/add")
    }

    /// A queue entry carries no policy: the turn it starts would run with the last turn's.
    @Test func queueingIsRefusedWhileTheModeChangeHasNotReachedCodex() async throws {
        let harness = try await H.started([], then: S.turnStarts())
        _ = try await harness.session.send(codexInput("go"))
        try await harness.session.apply(.mode(.bypass))
        await #expect(throws: AgentFailure.refused("Mode changed: wait for this turn to end, then send")) {
            _ = try await harness.session.send(codexInput("later", queue: true))
        }
        #expect(harness.methods.last == "turn/start")
    }

    /// A message already in the queue would start its turn under the policy Codex last got.
    /// When the mode's policy changes it is taken back and reported as dropped, so the
    /// composer can offer to send it again.
    @Test func aModeChangeTakesBackWhatWaitsInTheQueue() async throws {
        let id = UUID()
        let harness = try await queued(id, then: [S.expect("thread/queue/delete"), S.reply(["deleted": true]), S.turnEnds()])
        // A mode with the same policy leaves the queue alone.
        try await harness.session.apply(.mode(.acceptEdits))
        #expect(harness.methods.last == "thread/queue/add")
        try await harness.session.apply(.mode(.plan))
        #expect(harness.written.last?["method"] == "thread/queue/delete")
        #expect(harness.written.last?["params"] == ["threadId": .string(H.thread), "queuedSubmissionId": "queued-7"])
        #expect(await harness.events.wait { $0.contains(.inputState(clientId: id, .dropped)) })
        #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 1 })
        // Nothing is left to take back or to cancel, and no second turn was started.
        try await harness.session.apply(.mode(.bypass))
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await harness.session.cancelInput(id) }
        #expect(harness.methods.last == "thread/queue/delete")
        #expect(harness.methods.filter { $0 == "turn/start" }.count == 1)
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The entry could not be taken back, and Codex starts its turn under the old policy.
    /// The turn is interrupted as soon as it starts. Its message is in Codex's thread by
    /// then, so it is not reported as dropped: the user is told, and nothing offers a resend.
    @Test func aQueuedTurnThatStartsUnderTheOldPolicyIsInterruptedAtOnce() async throws {
        for refusal in [S.reply(["deleted": false]), S.error(-32_603, "secret")] {
            let id = UUID()
            let taken = S.note("item/completed", [
                "item": ["type": "userMessage", "id": "item-9", "clientId": .string(id.uuidString.lowercased()), "content": [["type": "text", "text": "later"]]],
                "threadId": .string(H.thread), "turnId": "turn-2",
            ])
            let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-2"]])
            // The interrupt is written on `turn/started`: the script waits for it before it
            // lets the message arrive.
            let harness = try await queued(id, then: [
                S.expect("thread/queue/delete"), refusal, S.turnEnds(), started,
                S.expect("turn/interrupt"), taken, S.reply([:]), S.turnEnds("turn-2", status: "interrupted"),
            ])
            try await harness.session.apply(.mode(.bypass))
            #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 2 })
            #expect(harness.written.last?["params"] == ["threadId": .string(H.thread), "turnId": "turn-2"])
            #expect(harness.methods.filter { $0 == "turn/interrupt" }.count == 1)
            #expect(await harness.events.wait { $0.contains(.notice(.warning("Stopped: this message was queued under the previous mode"))) })
            #expect(!harness.events.all.contains(.inputState(clientId: id, .dropped)))
            #expect(harness.events.turnEnds.last == TurnEnd(outcome: .interrupted, startedByAgent: false))
            _ = await harness.session.stop()
            #expect(harness.log.lines.last?.contains("queue-not-taken-back=1") == true)
            #expect(harness.log.lines.last?.contains("old-policy-turn-interrupted=1") == true)
            #expect(harness.transport.inner.unmetExpectations.isEmpty)
        }
    }

    /// The second line: the mode changes after the queued turn started and before its
    /// message is reported. The turn is interrupted when the message is.
    @Test func aQueuedTurnIsStoppedWhenTheModeChangesAfterItStarted() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started(stopWait: .milliseconds(20))
        _ = try await session.send(codexInput("go"))
        transport.silence()
        transport.onWrite { [transport] line in
            let answer = line["id"] ?? .null
            if line["method"] == "thread/queue/add" { transport.feed(["id": answer, "result": ["queuedSubmission": ["id": "queued-1"]]]) }
            if line["method"] == "thread/queue/delete" { transport.feed(["id": answer, "result": ["deleted": false]]) }
            return nil
        }
        let id = UUID()
        _ = try await session.send(codexInput("later", queue: true, id: id))
        transport.feed(["method": "turn/completed", "params": ["turn": ["id": "turn-1", "status": "completed"]]])
        transport.feed(["method": "turn/started", "params": ["threadId": .string(H.thread), "turn": ["id": "turn-2"]]])
        #expect(await events.wait { $0.contains(.turnStarted(id: "turn-2")) })
        #expect(!transport.written.contains { $0["method"] == "turn/interrupt" })
        try await session.apply(.mode(.bypass))
        transport.feed(["method": "item/completed", "params": [
            "item": ["type": "userMessage", "id": "item-9", "clientId": .string(id.uuidString.lowercased()), "content": [["type": "text", "text": "later"]]],
            "threadId": .string(H.thread), "turnId": "turn-2",
        ]])
        #expect(await codexEventually { transport.written.last?["method"] == "turn/interrupt" })
        #expect(transport.written.last?["params"] == ["threadId": .string(H.thread), "turnId": "turn-2"])
        #expect(await events.wait { $0.contains(.notice(.warning("Stopped: this message was queued under the previous mode"))) })
        #expect(!events.all.contains(.inputState(clientId: id, .dropped)))
        _ = await session.stop()
    }

    /// The agent begins a turn by itself after the mode was narrowed and before any message
    /// told Codex: that turn would run under the wider, old policy. It is stopped at once.
    @Test func anAgentStartedTurnUnderTheOldPolicyIsInterruptedAtOnce() async throws {
        let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-9"]])
        let narrowed = try await H.started([], then: [
            S.expect("account/read"), S.reply(["account": ["type": "chatgpt"]]), started, S.expect("turn/interrupt"), S.reply([:]),
            S.turnEnds("turn-9", status: "interrupted"),
        ], mode: .bypass)
        try await narrowed.session.apply(.mode(.rules))
        // Any line the session writes lets the script go on to the agent's turn.
        _ = try await narrowed.session.perform(.status)
        #expect(await narrowed.events.wait { !$0.compactMap(\.codexTurnEnd).isEmpty })
        #expect(narrowed.written.last?["params"] == ["threadId": .string(H.thread), "turnId": "turn-9"])
        #expect(narrowed.events.turnEnds == [TurnEnd(outcome: .interrupted, startedByAgent: true)])
        #expect(await narrowed.events.wait { $0.contains(.notice(.warning("Stopped: this turn began under the previous mode"))) })
        _ = await narrowed.session.stop()
        #expect(narrowed.log.lines.last?.contains("old-policy-turn-interrupted=1") == true)
    }

    /// A turn the agent starts while the mode is the one Codex has, and a turn the session
    /// starts itself after a mode change, are never stopped.
    @Test func aTurnUnderThePolicyThatHoldsIsLeftAlone() async throws {
        let started = S.note("turn/started", ["threadId": .string(H.thread), "turn": ["id": "turn-9"]])
        let harness = try await H.started([], then: [
            S.expect("account/read"), S.reply(["account": ["type": "chatgpt"]]), started, S.turnEnds("turn-9"),
        ] + S.turnStarts("turn-10") + [S.turnEnds("turn-10")])
        _ = try await harness.session.perform(.status)
        #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 1 })
        try await harness.session.apply(.mode(.bypass))
        _ = try await harness.session.send(codexInput("go"))
        #expect(await harness.events.wait { $0.compactMap(\.codexTurnEnd).count == 2 })
        #expect(!harness.methods.contains("turn/interrupt"))
        #expect(harness.events.notices.isEmpty)
    }

    /// The mode changes while the add is on its way: the entry is taken back as soon as
    /// Codex confirms it.
    @Test func anEntryAddedWhileTheModeChangedIsTakenBack() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started(stopWait: .milliseconds(20))
        _ = try await session.send(codexInput("go"))
        transport.silence()
        transport.onWrite { [transport] line in
            let answer = line["id"] ?? .null
            if line["method"] == "thread/queue/add" {
                try? await session.apply(.mode(.bypass))
                transport.feed(["id": answer, "result": ["queuedSubmission": ["id": "queued-1"]]])
            }
            if line["method"] == "thread/queue/delete" { transport.feed(["id": answer, "result": ["deleted": true]]) }
            return nil
        }
        let id = UUID()
        #expect(try await session.send(codexInput("later", queue: true, id: id)) == .queued)
        #expect(await events.wait { $0.contains(.inputState(clientId: id, .dropped)) })
        let states = events.all.filter { if case .inputState = $0 { true } else { false } }
        #expect(states.suffix(2) == [.inputState(clientId: id, .queued), .inputState(clientId: id, .dropped)])
        #expect(transport.written.last?["params"]?["queuedSubmissionId"] == "queued-1")
        _ = await session.stop()
    }

    @Test func deletingAnEntryByItsIdDropsItsMessage() async throws {
        let id = UUID()
        let harness = try await queued(id, then: [S.expect("thread/queue/delete"), S.reply(["deleted": true])])
        #expect(try await harness.session.perform(.queueDelete(id: "queued-7")) == .done)
        #expect(await harness.events.wait { $0.contains(.inputState(clientId: id, .dropped)) })
    }

    /// Codex already took the message: nothing was deleted, and nothing is reported as dropped.
    @Test func anEntryThatIsGoneIsNotReportedAsDropped() async throws {
        let id = UUID()
        let harness = try await queued(id, then: [
            S.expect("thread/queue/delete"), S.reply(["deleted": false]), S.expect("thread/queue/delete"), S.reply(["deleted": true]),
        ])
        await #expect(throws: AgentFailure.refused("not queued")) { try await harness.session.cancelInput(id) }
        // An entry the session did not add is deleted without a message to report.
        #expect(try await harness.session.perform(.queueDelete(id: "queued-other")) == .done)
        #expect(!harness.events.all.contains(.inputState(clientId: id, .dropped)))
    }

    @Test func aQueuedMessageTheTurnTookCanNoLongerBeTakenBack() async throws {
        let id = UUID()
        let taken = S.note("item/completed", [
            "item": ["type": "userMessage", "id": "item-9", "clientId": .string(id.uuidString.lowercased()), "content": [["type": "text", "text": "later"]]],
            "threadId": .string(H.thread), "turnId": "turn-1",
        ])
        let harness = try await queued(id, then: [S.expect("thread/queue/list"), taken, S.reply(["data": []])])
        _ = try await harness.session.perform(.queueList)
        #expect(await harness.events.wait { $0.contains(.inputState(clientId: id, .delivered)) })
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await harness.session.cancelInput(id) }
        #expect(harness.methods.last == "thread/queue/list")
    }

    /// An answer that names another message than the one being queued says nothing about it.
    @Test func aQueueAnswerForAnotherMessageChangesNothing() async throws {
        for named in [UUID().uuidString, "not-a-uuid"] {
            let add = [S.expect("thread/queue/add"), S.reply(["queuedSubmission": ["id": "queued-1", "clientUserMessageId": .string(named)]])]
            // The turn still runs when the session is stopped: its end is not waited for long.
            let harness = try await H.started([], then: S.turnStarts() + add, stopWait: .milliseconds(20))
            _ = try await harness.session.send(codexInput("go"))
            let id = UUID()
            #expect(try await harness.session.send(codexInput("later", queue: true, id: id)) == .queued)
            await #expect(throws: AgentFailure.unsupported("cancel input")) { try await harness.session.cancelInput(id) }
            _ = await harness.session.stop()
            await harness.events.waitForEnd()
            #expect(!harness.events.all.contains { if case .inputState = $0 { true } else { false } })
            #expect(harness.log.lines.last?.contains("queue-answer-unmatched=1") == true)
        }
    }

    @Test func anEntryWithoutAUsableIdIsQueuedButCannotBeTakenBack() async throws {
        let add = [S.expect("thread/queue/add"), S.reply(["queuedSubmission": ["id": "../x"]])]
        let harness = try await H.started([], then: S.turnStarts() + add)
        _ = try await harness.session.send(codexInput("go"))
        let id = UUID()
        #expect(try await harness.session.send(codexInput("later", queue: true, id: id)) == .queued)
        await #expect(throws: AgentFailure.unsupported("cancel input")) { try await harness.session.cancelInput(id) }
    }

    @Test func theQueueTheSessionTracksIsBounded() async throws {
        let add = (0..<CodexSession.maxQueued).flatMap { index in
            [S.expect("thread/queue/add"), S.reply(["queuedSubmission": ["id": .string("q\(index)")]])]
        }
        let harness = try await H.started([], then: S.turnStarts() + add)
        _ = try await harness.session.send(codexInput("go"))
        for _ in 0..<CodexSession.maxQueued {
            #expect(try await harness.session.send(codexInput("later", queue: true)) == .queued)
        }
        await #expect(throws: AgentFailure.refused("too many messages queued")) { _ = try await harness.session.send(codexInput("one more", queue: true)) }
        #expect(harness.methods.filter { $0 == "thread/queue/add" }.count == CodexSession.maxQueued)
    }

    // MARK: File search

    @Test func fileSearchIsRootedAtTheWorkingDirectory() async throws {
        let harness = try await H.started(["codex/file-search"])
        let found = try await harness.session.searchFiles("Host")
        #expect(harness.written.last?["params"] == ["query": "Host", "roots": [.string(H.cwd)]])
        // The match under another root and the one that climbs out of the folder are left out.
        #expect(found == [
            FileMatch(path: "Sources/MCHost", isDirectory: true),
            FileMatch(path: "Sources/MCHost/Engine/HostEngine.swift", isDirectory: false),
        ])
    }

    @Test func aQueryIsBoundedAndAnEmptyOneAsksNothing() async throws {
        let harness = try await H.started()
        #expect(try await harness.session.searchFiles("") == [])
        #expect(try await harness.session.searchFiles(" \n\t") == [])
        let unreadable = try await H.started([], then: [S.expect("fuzzyFileSearch"), S.reply(["matches": []])])
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await unreadable.session.searchFiles("Host") }
        let big = String(repeating: "q", count: CodexReplies.maxQueryBytes + 1)
        await #expect(throws: AgentFailure.refused("query size")) { _ = try await harness.session.searchFiles(big) }
        #expect(harness.wroteOnlyTheStart)
    }

    // MARK: Lists kept current

    @Test func whenTheSkillsChangeTheCatalogIsToldAgain() async throws {
        let harness = try await H.started(["codex/catalog"], then: S.turnStarts())
        @Sendable func catalogs(_ events: [AgentEvent]) -> [SessionCatalog] {
            events.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }
        }
        #expect(await harness.events.wait { catalogs($0).count == 2 })
        let skills = catalogs(harness.events.all).map { $0.commands.filter { $0.source == .skill }.map(\.name) }
        #expect(skills == [["example-skill"], ["example-skill", "new-skill"]])
        #expect(catalogs(harness.events.all)[1].models == catalogs(harness.events.all)[0].models)
        // The new skill can be typed at once.
        _ = try await harness.session.send(codexInput("/new-skill go"))
        #expect(input(harness) == [
            ["type": "text", "text": "$new-skill go", "text_elements": []],
            ["type": "skill", "name": "new-skill", "path": "/tmp/octopod-scripted/codex-home/skills/new-skill/SKILL.md"],
        ])
    }

    @Test func reloadingTheSkillsTellsTheCatalogOnlyWhenItChanged() async throws {
        let same = try #require(AgentScript.fixture("codex/handshake-reads").steps.last)
        let harness = try await H.started([], then: [
            S.expect("skills/list"), same, S.expect("skills/list"), S.error(-32_603, "secret"), S.expect("skills/list"), S.reply(["skills": []]),
        ] + S.turnStarts())
        #expect(try await harness.session.perform(.reloadSkills) == .done)
        await #expect(throws: AgentFailure.refused("rpc error -32603")) { _ = try await harness.session.perform(.reloadSkills) }
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await harness.session.perform(.reloadSkills) }
        #expect(harness.events.all.filter { if case .catalog = $0 { true } else { false } }.count == 1)
        // The skills Codex listed before are still the session's.
        _ = try await harness.session.send(codexInput("/example-skill go"))
        #expect(input(harness) == [
            ["type": "text", "text": "$example-skill go", "text_elements": []],
            ["type": "skill", "name": "example-skill", "path": .string(Self.skillPath)],
        ])
    }

    /// However many times Codex says the skills changed, one read runs at a time, and one
    /// more follows it.
    @Test func aStreamOfChangeNoticesStartsOneReadAtATime() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        @Sendable func reads() -> [JSONValue] { transport.written.filter { $0["method"] == "skills/list" } }
        let before = reads().count
        transport.silence()
        transport.feed(["method": "skills/changed", "params": [:]])
        #expect(await codexEventually { reads().count == before + 1 })
        for _ in 0..<50 { transport.feed(["method": "skills/changed", "params": [:]]) }
        // A notice the session reads after these: when it is told, the fifty were read.
        transport.feed(["method": "warning", "params": ["message": "marker"]])
        #expect(await events.wait { $0.contains(.notice(.warning("marker"))) })
        #expect(reads().count == before + 1)
        let skills: JSONValue = ["data": [["skills": [["name": "fresh"]]]]]
        transport.feed(["id": reads()[before]["id"] ?? .null, "result": skills])
        #expect(await codexEventually { reads().count == before + 2 })
        transport.feed(["id": reads()[before + 1]["id"] ?? .null, "result": skills])
        #expect(await events.wait { $0.contains { if case .catalog(let catalog) = $0 { catalog.commands.last?.name == "fresh" } else { false } } })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(reads().count == before + 2)
        _ = await session.stop()
    }

    /// A change notice that arrives during the handshake is not lost: its read follows the handshake.
    @Test func aChangeNoticeDuringTheHandshakeIsFollowedAfterIt() async throws {
        let transport = CodexHandTransport()
        let session = CodexSession(spec: H.spec(), transport: transport, clock: { CodexMapping.t0 }, log: { _ in })
        transport.feed(["method": "skills/changed", "params": [:]])
        try await session.start()
        #expect(await codexEventually { transport.written.filter { $0["method"] == "skills/list" }.count == 2 })
        #expect(transport.written.last?["method"] == "skills/list")
        _ = await session.stop()
    }
}
