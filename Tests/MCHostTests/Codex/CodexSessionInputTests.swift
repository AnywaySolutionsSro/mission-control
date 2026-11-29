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

    @Test func textThatOnlyLooksLikeACommandIsSentAsTyped() async throws {
        let texts = [
            "/init now", "say /init", "/disabled-skill go", "/unknown go", "/ example-skill", "/example-skillx", "/review the diff",
            "/" + String(repeating: "n", count: 200), "$example-skill", "/",
        ]
        let steps = S.turnStarts() + texts.dropFirst().flatMap { _ in [S.expect("turn/steer"), S.reply(["turnId": "turn-1"])] }
        let harness = try await H.started([], then: steps)
        for text in texts {
            _ = try await harness.session.send(codexInput(text))
            #expect(input(harness) == [["type": "text", "text": .string(text), "text_elements": []]], "\(text.prefix(20))")
        }
    }

    @Test func aTypedNameIsReadOnlyAsFarAsANameGoes() {
        #expect(CodexSession.typedSkill("/tidy the tests") == "tidy")
        #expect(CodexSession.typedSkill("  \n/tidy") == "tidy")
        #expect(CodexSession.typedSkill("/🙂 go") == "🙂")
        #expect(CodexSession.typedSkill("tidy") == nil); #expect(CodexSession.typedSkill("") == nil)
        #expect(CodexSession.typedSkill("/") == nil); #expect(CodexSession.typedSkill("/ tidy") == nil)
        #expect(CodexSession.typedSkill("/" + String(repeating: "n", count: CodexShown.nameLength)) != nil)
        #expect(CodexSession.typedSkill("/" + String(repeating: "n", count: CodexShown.nameLength + 1)) == nil)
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
        let big = String(repeating: "q", count: CodexReplies.maxQueryBytes + 1)
        await #expect(throws: AgentFailure.refused("query size")) { _ = try await harness.session.searchFiles(big) }
        #expect(harness.methods.count == 9)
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
        let harness = try await H.started([], then: [S.expect("skills/list"), same, S.expect("skills/list"), S.error(-32_603, "secret")])
        #expect(try await harness.session.perform(.reloadSkills) == .done)
        await #expect(throws: AgentFailure.refused("rpc error -32603")) { _ = try await harness.session.perform(.reloadSkills) }
        #expect(harness.events.all.filter { if case .catalog = $0 { true } else { false } }.count == 1)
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
