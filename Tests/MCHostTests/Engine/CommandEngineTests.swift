import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The palette's native commands and the `@` picker's file search, over the drivers.
@Suite(.timeLimit(.minutes(1))) struct CommandEngineTests {
    private func remote(_ key: LaptopKey?) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setPresence(.remote(key: key?.raw))
        return outbox
    }

    private func run(
        _ h: EngineHarness, _ id: String, _ command: SessionCommand, proof: PresenceProof? = nil, client: ClientOutbox? = nil
    ) async -> [ServerMessage] {
        await h.engine.handle(.runCommand(sessionId: id, command: command, proof: proof), client: client)
    }

    // MARK: Answers

    @Test func commandsAnswerOnlyTheAskingClient() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let table = CommandOutput.table(title: "Context", rows: [["Messages", "12%"]])
        drivers.last?.outputs[.context] = table
        let events = await h.subscribe()
        let (asking, other) = (ClientOutbox(), ClientOutbox())
        #expect(await run(h, id, .context, client: asking) == [.commandOutput(sessionId: id, command: .context, output: table)])
        #expect(drivers.last?.calls.performed == [.context])
        #expect(await received(other).isEmpty)
        #expect(await received(asking).isEmpty)
        #expect(!events.messages.contains { if case .commandOutput = $0 { true } else { false } })
        events.cancel()
    }

    @Test func aCommandOfAColdSessionStartsItsAgent() async throws {
        let next = ComposeAgent()
        next.outputs[.usage] = .text("44%")
        let (h, drivers) = try await composeHarness([ComposeAgent(), next])
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.stopAgent(of: id)
        #expect(await run(h, id, .usage) == [.commandOutput(sessionId: id, command: .usage, output: .text("44%"))])
        #expect(drivers.launched.count == 2)
    }

    @Test func failuresSayWhatTheUserCanDo() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        // The driver has no request for it: only the agent's own terminal can do it.
        #expect(await run(h, id, .mcpLogin(server: "github")) == [.error(HostEngine.terminalOnlyCommand)])
        #expect(await run(h, id, .fork(itemId: nil)) == [.error(HostEngine.terminalOnlyCommand)])
        drivers.last?.performFailure = .refused("Use the command palette for /mcp")
        #expect(await run(h, id, .mcpList) == [.error("Use the command palette for /mcp")])
        drivers.last?.performFailure = .timedOut("mcp_status")
        #expect(await run(h, id, .mcpList) == [.error("The agent did not answer in time.")])
        #expect(await run(h, id, .unknown) == [.error("unsupported command")])
        #expect(await run(h, "nope", .context) == [.error("unknown session")])
        try h.store.setDrive(.terminal, sessionId: id)
        #expect(await run(h, id, .context) == [.error("this conversation is open in a terminal")])
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await run(h, id, .context) == [.error("store failure")])
    }

    // MARK: Presence

    /// From a laptop, every command the agent's table says needs presence is refused without
    /// a proof, before the driver hears of it; the others run.
    @Test func presenceIsCheckedBeforeEveryCommandRuns() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        for name in SessionCommand.Name.allCases { agent.outputs[name] = .done }
        let laptop = LaptopKey()
        for command in SessionCommand.allSamples where command != .export && command != .addDirectory(path: "/tmp/extra") {
            let reply = await run(h, id, command, client: remote(laptop))
            if ClaudeParity.needsPresence(command) {
                #expect(reply == [.error(PresenceGate.Refusal.missing.message)], "\(command)")
                #expect(!agent.calls.performed.contains(command), "\(command)")
            } else {
                #expect(reply == [.commandOutput(sessionId: id, command: command.name, output: .done)], "\(command)")
            }
        }
        // With a proof of exactly that command it runs; a proof for another does not fit.
        let toggle = SessionCommand.mcpToggle(server: "github", enabled: false)
        let other = try laptop.proof(.command(sessionId: id, command: .mcpToggle(server: "github", enabled: true)), at: h.clock.now)
        #expect(await run(h, id, toggle, proof: other, client: remote(laptop)) == [.error(PresenceGate.Refusal.invalid.message)])
        let proof = try laptop.proof(.command(sessionId: id, command: toggle), at: h.clock.now)
        #expect(await run(h, id, toggle, proof: proof, client: remote(laptop)) == [
            .commandOutput(sessionId: id, command: .mcpToggle, output: .done)
        ])
        #expect(agent.calls.performed.filter { $0 == toggle }.count == 1)
        // The Studio's own window needs none.
        #expect(await run(h, id, .rewindFiles(itemId: "item-1", dryRun: false)) == [
            .commandOutput(sessionId: id, command: .rewindFiles, output: .done)
        ])
    }

    @Test func eachAgentsTableDecidesAndAgreesWithTheWire() {
        for command in SessionCommand.allSamples + [.unknown, .rewindFiles(itemId: "i", dryRun: false)] {
            #expect(HostEngine.commandNeedsPresence(command, agent: .claude) == ClaudeParity.needsPresence(command))
            #expect(HostEngine.commandNeedsPresence(command, agent: .codex) == CodexParity.needsPresence(command))
            #expect(command.needsPresence == ClaudeParity.needsPresence(command))
            #expect(HostEngine.commandNeedsPresence(command, agent: .unknown))
        }
    }

    // MARK: Fork

    @Test func forkStartsANewSessionOnTheNewConversation() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let parent = try await h.start(agent: .codex)
        await h.engine.enableCodexFork()
        let forked = "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5b"
        drivers.last?.outputs[.fork] = .forked(conversationId: forked.uppercased())
        let before = Set(await h.sessions().map(\.id))
        #expect(await run(h, parent, .fork(itemId: "item-3")) == [
            .commandOutput(sessionId: parent, command: .fork, output: .forked(conversationId: forked.uppercased()))
        ])
        let child = try #require(await h.sessions().first { !before.contains($0.id) })
        #expect(child.agent == .codex)
        #expect(child.projectPath == h.project)
        #expect(try h.store.launch(sessionId: child.id)?.conversationId == forked)
        #expect(h.recorder.specs.last?.conversation == .resume(id: forked))
        #expect(drivers.launched.first?.calls.performed == [.fork(itemId: "item-3")])
        #expect(await h.engine.forkParent(of: child.id) == parent)
        // The same conversation cannot be forked into a second session.
        #expect(await run(h, parent, .fork(itemId: nil)) == [.error("The agent refused the request.")])
        // An answer that is not a fork is passed on as it is.
        drivers.launched.first?.outputs[.fork] = .done
        #expect(await run(h, parent, .fork(itemId: nil)) == [.commandOutput(sessionId: parent, command: .fork, output: .done)])
    }

    /// Ruling: Codex fork stays off until a forked thread can be unloaded (Z1).
    @Test func codexForkIsOffForNow() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let parent = try await h.start(agent: .codex)
        drivers.last?.outputs[.fork] = .forked(conversationId: "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5b")
        #expect(await run(h, parent, .fork(itemId: nil)) == [.error(HostEngine.codexForkUnavailable)])
        #expect(drivers.last?.calls.performed.isEmpty == true)
        #expect(await h.sessions().count == 1)
        #expect(HostErrorCode(hostText: HostEngine.codexForkUnavailable) == .unavailable)
    }

    @Test func aForkThatCannotStartLeavesNoSession() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let parent = try await h.start(agent: .codex)
        await h.engine.enableCodexFork()
        drivers.last?.outputs[.fork] = .forked(conversationId: "not-a-conversation")
        #expect(await run(h, parent, .fork(itemId: nil)) == [.error("The agent refused the request.")])
        drivers.last?.outputs[.fork] = .forked(conversationId: "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5b")
        try h.breakTable("sessions")
        #expect(await run(h, parent, .fork(itemId: nil)) == [.error(HostEngine.resumeFailed)])
        #expect(await h.sessions().count == 1)
        #expect(HostEngine.refusalText(.pong(nonce: 1)) == HostEngine.resumeFailed)
    }

    // MARK: Folders

    @Test func aFolderIsAddedByStartingTheAgentAgainWithIt() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let extra = try h.makeFolder("extra")
        #expect(await run(h, id, .addDirectory(path: extra)) == [.commandOutput(sessionId: id, command: .addDirectory, output: .done)])
        let real = try #require(TranscriptTailer.realPath(extra))
        #expect(h.recorder.specs.last?.extraDirectories == [real])
        #expect(drivers.launched.count == 2)
        #expect(drivers.launched.first?.calls.stops == 1)
        // The same folder again changes nothing.
        #expect(await run(h, id, .addDirectory(path: extra)) == [.commandOutput(sessionId: id, command: .addDirectory, output: .done)])
        #expect(drivers.launched.count == 2)
        // Never while a turn runs.
        _ = await h.engine.handle(.sendText(sessionId: id, text: "work"))
        let second = try h.makeFolder("second")
        #expect(await run(h, id, .addDirectory(path: second)) == [.error(HostEngine.notBetweenTurns)])
    }

    @Test func aSessionHoldsABoundedNumberOfFolders() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.plantFolders((0..<HostEngine.maxExtraFolders).map { "/f\($0)" }, for: id)
        #expect(await run(h, id, .addDirectory(path: try h.makeFolder("one-more"))) == [.error(HostEngine.folderRefused)])
        #expect(drivers.launched.count == 1)
    }

    @Test(arguments: ["/", "/System", "/System/Library", "/usr/local", "/Users", "/private/var", "relative/path", "/nowhere/at/all", "/etc\u{1B}"])
    func broadSystemAndUnknownFoldersAreRefused(_ path: String) async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        #expect(await run(h, id, .addDirectory(path: path)) == [.error(HostEngine.folderRefused)])
        #expect(drivers.launched.count == 1)
    }

    @Test func theHomeFolderAndItsParentsAndFilesAreRefused() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let home = try h.makeFolder("home/someone")
        await h.engine.useProjectHome(home + "/")
        #expect(await h.engine.addableFolder(home) == nil)
        #expect(await h.engine.addableFolder(try h.makeFolder("home")) == nil)
        #expect(await h.engine.addableFolder(try h.makeFolder("home/someone/work")) != nil)
        // The agents' and the user's private folders, and Octopod's own data.
        for folder in ["home/someone/.claude", "home/someone/.codex/sessions", "home/someone/.ssh", "home/someone/Library/Keychains"] {
            #expect(await h.engine.addableFolder(try h.makeFolder(folder)) == nil, "\(folder)")
        }
        #expect(await h.engine.addableFolder(h.paths.root.path) == nil)
        #expect(HostEngine.isOtherUsersHome("/Users/someone-else/code", home: "/Users/someone"))
        #expect(!HostEngine.isOtherUsersHome("/Users/someone/code", home: "/Users/someone"))
        #expect(!HostEngine.isOtherUsersHome("/Users/someone", home: "/Users/someone"))
        #expect(!HostEngine.isOtherUsersHome("/Volumes/work/code", home: "/Users/someone"))
        try FileManager.default.createDirectory(at: h.paths.root.appendingPathComponent("attachments/s-1"), withIntermediateDirectories: true)
        #expect(await h.engine.addableFolder(h.paths.root.appendingPathComponent("attachments/s-1").path) == nil)
        let file = h.base.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        #expect(await h.engine.addableFolder(file.path) == nil)
    }

    @Test func aCodexSessionCannotBeGivenAFolder() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(agent: .codex)
        #expect(await run(h, id, .addDirectory(path: try h.makeFolder("extra"))) == [.error(HostEngine.terminalOnlyCommand)])
    }

    // MARK: Files

    @Test func searchFilesAsksTheAgent() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        drivers.last?.matches = (0..<300).map { FileMatch(path: "src/f\($0).swift", isDirectory: false) }
        let requestId = UUID()
        let reply = await h.engine.handle(.searchFiles(sessionId: id, query: "f1", requestId: requestId))
        guard case .fileMatches(let session, let request, let items) = reply.first else { return #expect(Bool(false)) }
        #expect((session, request, items.count) == (id, requestId, HostEngine.maxFileMatches))
        #expect(drivers.last?.calls.searches == ["f1"])
        let long = String(repeating: "q", count: HostEngine.maxQueryBytes + 1)
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: long, requestId: requestId)) == [.error("invalid message")])
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: "a\u{1B}", requestId: requestId)) == [.error("invalid message")])
        #expect(await h.engine.handle(.searchFiles(sessionId: "nope", query: "a", requestId: requestId)) == [.error("unknown session")])
        drivers.last?.searchFailure = .timedOut("file_suggestions")
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: "a", requestId: requestId)) == [
            .error("The agent did not answer in time.")
        ])
        try h.store.setDrive(.terminal, sessionId: id)
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: "a", requestId: requestId)) == [
            .error("this conversation is open in a terminal")
        ])
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: "a", requestId: requestId)) == [.error("store failure")])
    }

    @Test func searchFilesIsRateLimitedPerClient() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let (fast, other) = (ClientOutbox(), ClientOutbox())
        var replies: [[ServerMessage]] = []
        for n in 0..<30 {
            replies.append(await h.engine.handle(.searchFiles(sessionId: id, query: "q\(n)", requestId: UUID()), client: fast))
        }
        #expect(replies.last == [.error("slow down")])
        #expect(replies.filter { $0 == [.error("slow down")] }.count == 30 - HostEngine.maxSearchesPerSecond)
        // Another client is not slowed by it, and a second later this one may search again.
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: "q", requestId: UUID()), client: other).first != .error("slow down"))
        h.clock.advance(by: 1)
        #expect(await h.engine.handle(.searchFiles(sessionId: id, query: "q", requestId: UUID()), client: fast).first != .error("slow down"))
        // Many clients: the quiet ones are forgotten.
        for _ in 0...HostEngine.maxSearchClients {
            _ = await h.engine.handle(.searchFiles(sessionId: id, query: "q", requestId: UUID()), client: ClientOutbox())
        }
        h.clock.advance(by: 2)
        _ = await h.engine.handle(.searchFiles(sessionId: id, query: "q", requestId: UUID()), client: fast)
        #expect(await h.engine.searchClientCount == 1)
    }
}

/// Task I3 fix round: a command's output names the request it answers.
@Suite(.timeLimit(.minutes(1))) struct CommandRequestIdTests {
    @Test func theOutputEchoesTheRequestId() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        drivers.last?.outputs[.context] = .text("12%")
        let requestId = UUID()
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .context, requestId: requestId))
            == [.commandOutput(sessionId: id, command: .context, output: .text("12%"), requestId: requestId)])
        let line = try LineCodec.encode(ServerMessage.commandOutput(sessionId: id, command: .context, output: .done))
        #expect(try LineCodec.decode(ServerMessage.self, from: line) == .commandOutput(sessionId: id, command: .context, output: .done))
    }
}

/// Review minor: the `@` picker of a session whose agent is not running is answered from the
/// session's folder; no agent is started for it.
@Suite(.timeLimit(.minutes(1))) struct ColdFileSearchTests {
    @Test func aColdSessionIsSearchedByTheHost() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.stopAgent(of: id)
        try h.makeFolder("projects/demo/Sources/Parser")
        try Data("x".utf8).write(to: URL(fileURLWithPath: h.project + "/Sources/Parser/Lexer.swift"))
        try h.makeFolder("projects/demo/node_modules/lexer")
        let requestId = UUID()
        let reply = await h.engine.handle(.searchFiles(sessionId: id, query: "LEXER", requestId: requestId))
        #expect(reply == [.fileMatches(sessionId: id, requestId: requestId, items: [
            FileMatch(path: "Sources/Parser/Lexer.swift", isDirectory: false)
        ])])
        #expect(drivers.launched.count == 1)
    }

    @Test func theWalkIsBounded() throws {
        let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-find-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: base) }
        var deep = base
        for level in 0..<12 { deep = deep.appendingPathComponent("d\(level)") }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let all = FileSearch.matches("", in: base.path, limit: 100)
        #expect(all.first == FileMatch(path: "d0/", isDirectory: true))
        #expect(all.count <= FileSearch.maxDepth + 1)
        #expect(FileSearch.matches("d1", in: base.path, limit: 1).count == 1)
        #expect(FileSearch.matches("x", in: "/nowhere/at/all", limit: 10).isEmpty)
    }
}
