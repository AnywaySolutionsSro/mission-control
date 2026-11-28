import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-LIVE B3: a Claude turn that ended while the host was down left the session `working`
/// (its Stop hook found no host). At start the transcript tail, else the pane, says so.
enum TurnLines {
    static let prompt = #"{"type":"user","message":{"role":"user","content":"Reply with hi."},"promptSource":"typed"}"#
    static let text = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"hi"}],"stop_reason":"end_turn"}}"#
    static let toolUse = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{}}]}}"#
    static let toolResult = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"ok"}]}}"#
    static let stopHooks = #"{"type":"system","subtype":"stop_hook_summary","hookCount":1}"#
    static let duration = #"{"type":"system","subtype":"turn_duration","durationMs":2000}"#
    static let interrupted = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#
    static let command = #"{"type":"user","message":{"role":"user","content":"<command-name>/effort</command-name>"}}"#
    static let meta = #"{"type":"user","isMeta":true,"message":{"role":"user","content":"Caveat: injected"}}"#
    static let snapshot = #"{"type":"file-history-snapshot","snapshot":{}}"#
    static let otherSystem = #"{"type":"system","subtype":"api_error"}"#
}

@Suite struct ClaudeTurnEndTests {
    private func ended(_ lines: String...) -> Bool? {
        var state = ClaudeTurnEnd()
        for line in lines { state.consume(Substring(line)) }
        return state.ended
    }

    @Test func aTurnClosedByItsDurationOrStopHooksHasEnded() {
        #expect(ended(TurnLines.prompt, TurnLines.text, TurnLines.stopHooks, TurnLines.duration) == true)
        #expect(ended(TurnLines.prompt, TurnLines.text, TurnLines.duration) == true)
        // What Claude Code writes after a turn (snapshots, slash commands, meta) changes nothing.
        #expect(ended(TurnLines.text, TurnLines.duration, TurnLines.snapshot, TurnLines.command, TurnLines.meta) == true)
        // An interrupt ends the turn too.
        #expect(ended(TurnLines.prompt, TurnLines.toolUse, TurnLines.interrupted) == true)
    }

    @Test func aTurnUnderWayHasNotEnded() {
        #expect(ended(TurnLines.prompt) == false)
        #expect(ended(TurnLines.prompt, TurnLines.text) == false)
        #expect(ended(TurnLines.prompt, TurnLines.toolUse) == false)
        #expect(ended(TurnLines.toolUse, TurnLines.toolResult) == false)
        // A prompt after the last turn's end starts the next one.
        #expect(ended(TurnLines.text, TurnLines.duration, TurnLines.prompt) == false)
    }

    @Test func nothingThatMattersMeansUnknown() {
        #expect(ended() == nil)
        #expect(ended(TurnLines.snapshot, TurnLines.meta, TurnLines.command, TurnLines.otherSystem, "not json", "{}") == nil)
        // A user record cut short, or one with nothing to read.
        #expect(ended(#"{"type":"user","message":"#, #"{"type":"user","message":{"content":[]}}"#) == nil)
    }

    @Test func readsOnlyTheTailOfTheTranscript() throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let filler = #"{"type":"file-history-snapshot","pad":""# + String(repeating: "x", count: 400) + "\"}"
        try dir.append([TurnLines.prompt] .joined() + "\n" + Array(repeating: filler, count: 20).joined(separator: "\n") + "\n")
        try dir.append(TurnLines.text + "\n" + TurnLines.duration + "\n")
        // The prompt lies before the tail read: only the turn's end is seen.
        #expect(ClaudeTurnEnd.read(path: dir.transcript.path, root: dir.root.path, tailBytes: 1_000) == true)
        // The tail's first line may be cut, so it is always dropped.
        #expect(ClaudeTurnEnd.read(path: dir.transcript.path, root: dir.root.path, tailBytes: TurnLines.duration.utf8.count + 1) == nil)
        #expect(ClaudeTurnEnd.read(path: dir.root.appendingPathComponent("missing.jsonl").path, root: dir.root.path) == nil)
    }

    @Test func aTailWithinTheFileStartsThere() throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        var tailer = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
        try dir.append("aaaa\nbbbb\ncccc\n")
        #expect(tailer.skipToTail(keeping: 8) == .read(more: false))
        var lines: [String] = []
        _ = tailer.poll { if case .line(let line) = $0 { lines.append(String(line)) } }
        #expect(lines == ["bb", "cccc"])
        // A tail longer than the file reads all of it.
        var whole = TranscriptTailer(path: dir.transcript.path, allowedRoot: dir.root.path)
        #expect(whole.skipToTail(keeping: 1_000) == .read(more: false))
        #expect(whole.offset == 0)
    }
}

@Suite struct TurnReconcileTests {
    private struct Harness {
        let h: EngineHarness
        let dir: TranscriptDir
        let lines = LogRecorder()

        init(screen: String = "✻ Thinking…\n⏸ manual mode on · esc to interrupt", live: Bool = true) throws {
            let dir = try TranscriptDir()
            let transcript = dir.transcript
            self.dir = dir
            let name = SessionNaming.name(project: "demo", id: "s-1")
            h = try EngineHarness(
                respond: { args in
                    switch args.first {
                    case "list-sessions": ProcessResult(status: 0, stdout: Data((live ? name : "").utf8), stderr: Data())
                    case "capture-pane": ProcessResult(status: 0, stdout: Data(screen.utf8), stderr: Data())
                    default: ProcessResult(status: 0, stdout: Data(), stderr: Data())
                    }
                },
                log: lines.record,
                background: BackgroundTaskWatch(root: dir.root, locate: { _ in transcript }))
        }

        func cleanup() {
            h.cleanup()
            dir.cleanup()
        }

        func write(_ lines: String...) throws {
            try dir.append(lines.joined(separator: "\n") + "\n")
        }
    }

    private func withReconcile(
        screen: String = "✻ Thinking…\n⏸ manual mode on · esc to interrupt", live: Bool = true,
        _ body: (Harness) async throws -> Void
    ) async throws {
        let harness = try Harness(screen: screen, live: live)
        defer { harness.cleanup() }
        try await body(harness)
    }

    @Test func aTurnThatEndedWhileTheHostWasDownIsIdleAfterTheStart() async throws {
        try await withReconcile { r in
            try r.h.addSession(status: .working)
            try r.write(TurnLines.prompt, TurnLines.text, TurnLines.stopHooks, TurnLines.duration)
            try await r.h.engine.start()
            #expect(try r.h.session()?.status == .idle)
            #expect(r.lines.all.contains { $0.contains("ended its turn while the host was away") })
        }
    }

    @Test func aTurnStillUnderWayStaysWorkingWhateverThePaneShows() async throws {
        try await withReconcile(screen: "❯ \n⏸ manual mode on") { r in
            try r.h.addSession(status: .working)
            try r.write(TurnLines.prompt, TurnLines.toolUse)
            await r.h.engine.reconcileWorkingSessions()
            #expect(try r.h.session()?.status == .working)
            #expect(!r.h.runner.calls.contains { $0.first == "capture-pane" })
        }
    }

    @Test(arguments: [("❯ \n⏸ manual mode on", SessionStatus.idle), ("✻ Thinking…\n⏸ manual mode on · esc to interrupt", .working)])
    func withoutATranscriptThePaneDecides(screen: String, status: SessionStatus) async throws {
        try await withReconcile(screen: screen) { r in
            try r.h.addSession(status: .working)
            await r.h.engine.reconcileWorkingSessions()
            #expect(try r.h.session()?.status == status)
        }
    }

    @Test func aSessionWithoutATranscriptPathGoesByThePane() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let name = SessionNaming.name(project: "demo", id: "s-1")
        let h = try EngineHarness(
            respond: { args in
                ProcessResult(status: 0, stdout: Data((args.first == "list-sessions" ? name : "❯ \n⏸ manual mode on").utf8), stderr: Data())
            },
            background: BackgroundTaskWatch(root: dir.root, locate: { _ in nil }))
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.reconcileWorkingSessions()
        #expect(try h.session()?.status == .idle)
    }

    @Test func onlyWorkingClaudeSessionsWithAPaneAreLookedAt() async throws {
        try await withReconcile(screen: "❯ \n⏸ manual mode on") { r in
            try r.h.addSession(id: "s-1", status: .waitingOnMe)
            try r.h.addSession(id: "cx", status: .working, agent: .codex)
            // Not in tmux: recovery's to handle.
            try r.h.addSession(id: "gone", status: .working)
            try r.write(TurnLines.text, TurnLines.duration)
            await r.h.engine.reconcileWorkingSessions()
            #expect(try r.h.session("s-1")?.status == .waitingOnMe)
            #expect(try r.h.session("cx")?.status == .working)
            #expect(try r.h.session("gone")?.status == .working)
        }
    }

    @Test func anUnreadablePaneOrTmuxLeavesTheSessionWorking() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(
            respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data("boom".utf8)) }, log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.reconcileWorkingSessions()
        #expect(try h.session()?.status == .working)
        #expect(lines.all.contains { $0.contains("could not check the sessions left working") })
    }

    @Test func aPaneThatCannotBeReadIsOnlyLogged() async throws {
        let lines = LogRecorder()
        let name = SessionNaming.name(project: "demo", id: "s-1")
        let h = try EngineHarness(
            respond: { args in
                args.first == "list-sessions"
                    ? ProcessResult(status: 0, stdout: Data(name.utf8), stderr: Data())
                    : ProcessResult(status: 1, stdout: Data(), stderr: Data())
            },
            log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.reconcileWorkingSessions()
        #expect(try h.session()?.status == .working)
        #expect(lines.all.contains { $0.contains("could not read the screen of session s-1") })
    }

    @Test func aStoreFailureIsOnlyLogged() async throws {
        try await withReconcile { r in
            try r.h.store.rawDatabase.execute("DROP TABLE sessions")
            await r.h.engine.reconcileWorkingSessions()
            #expect(r.lines.all.contains { $0.contains("could not check the sessions left working") })
        }
    }
}
