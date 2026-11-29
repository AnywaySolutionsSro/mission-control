import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C4: the mention picker's search, the command list when it changes, image attachments and
/// history, against scripted `claude` processes.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeSessionFilesTests {
    private typealias H = SessionHarness
    private typealias C = CommandHarness

    /// A reader that takes `delay` before it reads.
    private static func slow(_ delay: Duration) -> ClaudeFiles {
        ClaudeFiles(
            images: { mentions, folder, _ in
                Thread.sleep(forTimeInterval: ClaudeSession.seconds(delay))
                return ClaudeAttachments.images(mentions, folder: folder)
            },
            history: { id, cwd, projects in
                Thread.sleep(forTimeInterval: ClaudeSession.seconds(delay))
                return ClaudeHistory.read(conversationId: id, cwd: cwd, projects: projects)
            })
    }

    /// A reader that waits for `gate` before it reads: it cannot finish until the test opens it.
    private static func gated(_ gate: BlockingGate) -> ClaudeFiles {
        ClaudeFiles(
            images: { mentions, folder, _ in
                gate.wait()
                return ClaudeAttachments.images(mentions, folder: folder)
            },
            history: { id, cwd, projects in
                gate.wait()
                return ClaudeHistory.read(conversationId: id, cwd: cwd, projects: projects)
            })
    }

    private static func withImage(_ path: String, id: UUID, text: String = "look") -> AgentInput {
        AgentInput(clientId: id, text: text, mentions: [ClaudeAttachmentsTests.image(path)], queueForNextTurn: false)
    }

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

    @Test func aSearchAnswerWithoutAListIsNotAnEmptyResult() async throws {
        let scratch = try ScratchHome()
        let script = H.script([C.expect("file_suggestions"), C.answer(#"{"suggestions":null}"#), C.expect("file_suggestions", as: "r2"),
                               C.answer(#"{"suggestions":[{"path":"a.txt"}],"cwd":"\#(scratch.project)"}"#, to: "r2")])
        let (session, _) = H.make(script, spec: C.spec(in: scratch))
        try await session.start()
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await session.searchFiles("a") }
        // The folder's real path is the session's too.
        #expect(try await session.searchFiles("a") == [FileMatch(path: "a.txt", isDirectory: false)])
        #expect(await session.realFolder == scratch.project)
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

    @Test func anImageReadThatTakesTooLongRefusesTheMessage() async throws {
        let scratch = try ScratchHome()
        try ClaudeAttachmentsTests.png.write(to: URL(fileURLWithPath: scratch.project + "/shot.png"))
        let transport = ScriptedTransport(H.script([H.expectUser]))
        let session = H.session(transport, spec: C.spec(in: scratch), writeTimeout: .milliseconds(20))
        let gate = BlockingGate()
        defer { gate.open() }
        await session.use(Self.gated(gate))
        try await session.start()
        // The read cannot finish while the gate is closed: the caller was held for the bound,
        // not for the read.
        await #expect(throws: AgentFailure.refused("image unreadable")) { _ = try await session.send(Self.withImage("shot.png", id: H.first)) }
        #expect(transport.written.count == 1)
        #expect(await !session.sent.contains(H.first))
    }

    @Test func aMessageDoesNotOvertakeOneWhoseImagesAreBeingRead() async throws {
        let scratch = try ScratchHome()
        try ClaudeAttachmentsTests.png.write(to: URL(fileURLWithPath: scratch.project + "/shot.png"))
        let (session, transport) = H.make(H.script([H.expectUser, H.expectUser, H.expectUser]), spec: C.spec(in: scratch))
        await session.use(Self.slow(.milliseconds(100)))
        try await session.start()
        let first = Task { try await session.send(Self.withImage("shot.png", id: H.first, text: "first")) }
        await H.eventually("the first send") { await session.sendTail != nil }
        let afterFirst = await session.sendTail
        let second = Task { try await session.send(H.input("second", id: H.second)) }
        // Each send puts its own task at the tail: the second is in line once the tail changed.
        await H.eventually("the second send") { await session.sendTail != afterFirst }
        let third = Task { try await session.send(Self.withImage("shot.png", id: UUID(), text: "third")) }
        _ = try await (first.value, second.value, third.value)
        let texts = transport.written.dropFirst().map { line in
            line["message"]?["content"]?.stringValue ?? ClaudeWireRead.list(line["message"]?["content"]) { $0["text"]?.stringValue }.joined()
        }
        #expect(texts == ["first", "second", "third"])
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

    @Test func aForkPointOutsideWhatWasReadShowsNoMessageOfTheSource() async throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        let spec = C.spec(in: scratch, conversation: .fork(id: ScratchHome.conversation, at: "an-item-read-long-ago"))
        let (fork, _) = H.make(H.script(), spec: spec)
        // Which messages came before the fork cannot be told: none is shown, and a notice says why.
        #expect(try await fork.history() == [
            TimelineItem(id: "notice:claude:history", at: MapperHarness.t0, kind: .notice(text: "The conversation before this fork is too long to show here.")),
        ])
    }

    @Test func aHistoryReadThatTakesTooLongTimesOut() async throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        let (session, _) = H.make(H.script(), spec: C.spec(in: scratch), timeout: .milliseconds(20))
        let gate = BlockingGate()
        defer { gate.open() }
        await session.use(Self.gated(gate))
        // The read cannot finish while the gate is closed: the call returned on the bound.
        await #expect(throws: AgentFailure.timedOut("history")) { _ = try await session.history() }
    }
}
