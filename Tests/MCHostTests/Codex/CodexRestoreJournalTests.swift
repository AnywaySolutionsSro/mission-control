import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5, against real journals: one a `Journal` wrote to a temp folder, pinned, cut and with
/// streamed pieces dropped from its ring, and the journal fixtures themselves.
@Suite(.timeLimit(.minutes(2)))
struct CodexRestoreJournalTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore

    private static func note(_ method: String, _ params: JSONValue) -> Data {
        Data(ScriptMatcher.text(["method": .string(method), "params": params]).utf8)
    }

    private static func line(_ value: JSONValue) -> Data {
        Data(ScriptMatcher.text(value).utf8)
    }

    /// The lines of a turn up to its streamed answer: the host's `turn/start`, its answer,
    /// `turn/started`, and 30 pieces of the message.
    private static func begin(_ turn: Int, in journal: inout Journal) throws {
        let id = JSONValue.number(Double(10 + turn))
        let name = JSONValue.string("turn-\(turn)")
        let write = UUID(uuidString: String(format: "00000000-0000-4000-8000-0000000000%02d", turn))
        _ = try journal.append(.hostToAgent, line: line(["id": id, "method": "turn/start", "params": ["threadId": .string(H.thread)]]), id: write)
        _ = try journal.append(.agentToHost, line: line(["id": id, "result": ["turn": ["id": name, "status": "inProgress"]]]), id: nil)
        _ = try journal.append(.agentToHost, line: note("turn/started", ["threadId": .string(H.thread), "turn": ["id": name]]), id: nil)
        for _ in 0..<30 {
            let piece: JSONValue = ["itemId": .string("msg-\(turn)"), "delta": "x", "threadId": .string(H.thread), "turnId": name]
            _ = try journal.append(.agentToHost, line: note("item/agentMessage/delta", piece), id: nil)
        }
    }

    /// The complete message of a turn and the turn's end. Returns the end's number.
    private static func finish(_ turn: Int, in journal: inout Journal) throws -> Int64 {
        let name = JSONValue.string("turn-\(turn)")
        let item: JSONValue = ["type": "agentMessage", "id": .string("msg-\(turn)"), "text": .string("answer \(turn)")]
        _ = try journal.append(.agentToHost, line: note("item/completed", ["item": item, "threadId": .string(H.thread), "turnId": name]), id: nil)
        let end = note("turn/completed", ["threadId": .string(H.thread), "turn": ["id": name, "status": "completed"]])
        return try journal.append(.agentToHost, line: end, id: nil).seq
    }

    @Test func aJournalThatWasPinnedCutAndLostItsStreamedPiecesRestores() async throws {
        let fixture = try JournalFixture()
        let limits = JournalLimits(segmentBytes: 2_048, ephemeralBytes: 1_024)
        var journal = try fixture.make(limits: limits, ephemeralPrefixes: CodexLaunch.ephemeralPrefixes)
        // The trusted start, pinned where `CodexLaunch.endsHandshake` says: after the last read.
        for record in R.head("codex/journal-mid-turn", 18) { _ = try journal.append(record.direction, line: record.line, id: record.id) }
        journal.pin(through: 18)
        // Three whole turns, the journal cut after each, as `isCheckpoint` allows.
        var cut = 0
        for turn in 1...3 {
            try Self.begin(turn, in: &journal)
            cut += journal.checkpoint(through: try Self.finish(turn, in: &journal)).count
        }
        #expect(cut > 0)
        // A fourth turn that still runs, with a command waiting for its approval.
        try Self.begin(4, in: &journal)
        let command = CodexMapping.command("exec-4")
        _ = try journal.append(.agentToHost, line: Self.note("item/started", ["item": command, "threadId": .string(H.thread), "turnId": "turn-4"]), id: nil)
        let ask: JSONValue = ["id": 7, "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(H.thread), "turnId": "turn-4", "itemId": "exec-4", "kind": "command", "command": "ls", "cwd": .string(H.cwd),
            "availableDecisions": ["accept", "decline"],
        ]]
        let last = try journal.append(.agentToHost, line: Self.line(ask), id: nil).seq

        let replay = try #require(JournalReader.read(directory: fixture.directory, limits: limits))
        // The handshake is kept, earlier turns and old pieces are gone, and no line was too long.
        #expect(replay.records.prefix(18).map(\.seq) == Array(1...18))
        #expect(replay.gaps.count >= 2 && replay.drops.isEmpty && replay.records.count < Int(last) - 60)

        let (session, transport) = R.make(replay: replay)
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(transport.written.isEmpty)
        // The turn that runs and its open request are the journal's.
        #expect(await session.currentTurnId == "turn-4")
        #expect(await events.wait { !$0.compactMap(\.codexApproval).isEmpty })
        #expect(events.approvals.map(\.id) == [AgentRequestID(raw: "7")])
        #expect(events.all.count { if case .ready = $0 { true } else { false } } == 1)
        #expect(events.all.count { if case .catalog = $0 { true } else { false } } == 1)
        // Every message that is shown is a complete one, each once; no turn is left open but the last.
        let texts = events.all.compactMap(\.codexItem).compactMap { item -> String? in
            if case .assistantText(let text) = item.kind { text } else { nil }
        }
        #expect(Set(texts).count == texts.count && texts.allSatisfy { $0.hasPrefix("answer ") })
        let started = events.all.compactMap { event -> String? in if case .turnStarted(let id) = event { id } else { nil } }
        #expect(started.last == "turn-4" && Set(started).count == started.count)
        #expect(events.all.count { if case .turnEnded = $0 { true } else { false } } == started.count - 1)
        #expect(!events.all.contains(.notice(.warning(CodexSession.incompleteHistoryWarning))))
        // The request is answered once, a message joins the turn, and the ids go on above the journal.
        try await session.answer(AgentRequestID(raw: "7"), with: .allow(scope: .once, switchMode: nil))
        #expect(try await session.send(codexInput("more")) == .injected)
        #expect(transport.written.first == ["id": 7, "result": ["decision": "accept"]])
        #expect(transport.written.last?["params"]?["expectedTurnId"] == "turn-4")
        #expect(transport.written.last?["id"] == .number(Double(last + 1)))
    }

    // MARK: The fixtures

    @Test func theJournalFixturesNameNoPersonalData() throws {
        for fixture in R.fixtures {
            let replay = R.replay(fixture)
            for record in replay.records {
                // A record's line is Base64 in the file, so the folder's own scan cannot read it.
                let text = String(decoding: record.line, as: UTF8.self)
                #expect(!text.contains(NSHomeDirectory()), "\(fixture) record \(record.seq) names the real home")
                for (pattern, what) in AgentScriptTests.personalPatterns {
                    #expect(text.range(of: pattern, options: .regularExpression) == nil, "\(fixture) record \(record.seq) holds \(what)")
                }
                #expect(record.id.map { $0.uuidString.hasPrefix("00000000-0000-4000-8000-") } ?? (record.direction == .agentToHost))
            }
            #expect(replay.records.map(\.seq) == Array(1...Int64(replay.records.count)))
            #expect(replay.records.first?.direction == .hostToAgent)
        }
    }

    /// How each journal fixture is made: the script of its turn, how many steps of it run,
    /// and whether the approval is answered.
    private static let recipes: [String: (turn: String, steps: Int, answers: Bool)] = [
        "idle": ("codex/turn", .max, false), "mid-turn": ("codex/turn", 8, false), "open-approval": ("codex/approval-accept", 6, false),
        "answered-approval": ("codex/approval-accept", .max, true), "exited": ("codex/crash", .max, false),
    ]

    /// The fixtures are what a live session leaves in a journal: each is made again here,
    /// from the scripts of the session tests, and compared. The lines of each direction must
    /// be the same, in the same order. How the two directions interleave is the broker's to say.
    @Test(arguments: ["idle", "mid-turn", "open-approval", "answered-approval", "exited"])
    func theJournalFixturesAreWhatALiveSessionJournals(_ name: String) async throws {
        let recipe = try #require(Self.recipes[name])
        let fixture = "codex/journal-\(name)"
        let expected = R.replay(fixture)
        let trusted = !R.untrusted.contains(fixture)
        let steps = H.script(trusted ? H.trustedStart : H.untrustedStart).steps + H.script([recipe.turn]).steps.prefix(recipe.steps)
        let transport = CodexJournalingTransport(AgentScript(steps: steps))
        let session = CodexSession(
            spec: H.spec(folderTrusted: trusted), transport: transport, clock: { R.hostTime }, stopWait: .milliseconds(20), log: { _ in })
        let events = CodexEvents(session.events)
        try await session.start()
        _ = try await session.send(codexInput("go", id: R.message))
        if recipe.answers {
            #expect(await events.wait { !$0.compactMap(\.codexApproval).isEmpty })
            try await session.answer(R.approval, with: .allow(scope: .once, switchMode: nil))
        }
        let entries = expected.records.count + (expected.exit == nil ? 0 : 1)
        #expect(await codexEventually { transport.entries.count >= entries })
        let made = JournalFileScan.parse(transport.journal, floor: 1, limits: JournalLimits())
        for direction in [JournalRecord.Direction.agentToHost, .hostToAgent] {
            let lines = made.records.filter { $0.direction == direction }.map { String(decoding: $0.line, as: UTF8.self) }
            #expect(lines == expected.records.filter { $0.direction == direction }.map { String(decoding: $0.line, as: UTF8.self) })
        }
        #expect(made.exit?.exit == expected.exit && !made.corrupt)
        #expect(made.records.map(\.at) == made.records.map { R.time($0.seq) })
        _ = await session.stop()
    }
}
