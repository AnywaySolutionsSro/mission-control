import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// W4-LIVE B1: an interrupt before Claude answered puts the prompt back into Claude's input
/// box (Claude Code 2.1.332), and the next message typed is appended to it. The interrupt
/// check clears the box once Claude is back at its prompt.
@Suite struct ClaudeInputBoxTests {
    static let rule = String(repeating: "─", count: 60)

    static func box(_ lines: String...) -> String {
        "  ⎿  Interrupted · What should Claude do instead?\n\n◐ medium · /effort\n\(rule)\n"
            + lines.joined(separator: "\n") + "\n\(rule)\n  Haiku 5.5 · 7d 35%\n  ⏸ manual mode on\n"
    }

    @Test func readsWhatTheInputBoxHolds() {
        #expect(ClaudeInputBox.read(Self.box("❯ ")) == .init(text: "", rows: 1))
        #expect(ClaudeInputBox.read(Self.box("❯ Write an essay. No tools.")) == .init(text: "Write an essay. No tools.", rows: 1))
        // Wrapped or multi-line text: every row up to the closing rule.
        #expect(ClaudeInputBox.read(Self.box("❯ Write a 600-word story about a", "  fox. No tools.")) == .init(
            text: "Write a 600-word story about a\nfox. No tools.", rows: 2))
    }

    @Test func aScreenWithoutTheBoxHasNoInput() {
        #expect(ClaudeInputBox.read("> \n⏸ manual mode on") == nil)
        // A prompt echoed in the conversation is not in a box.
        #expect(ClaudeInputBox.read("❯ an earlier prompt\n⏺ answer\n") == nil)
        // A box whose first row is not the prompt (a dialog drawn between rules).
        #expect(ClaudeInputBox.read("\(Self.rule)\n Do you want to proceed?\n\(Self.rule)\n") == nil)
        // Only one rule.
        #expect(ClaudeInputBox.read("\(Self.rule)\n❯ text\n") == nil)
    }
}

@Suite struct InterruptClearsTheInputTests {
    private static let settleFast = DialogTiming(
        pollInterval: .milliseconds(1), launchPolls: 0, stallAfter: 10, interruptSettle: .milliseconds(1))

    /// Hands out `screens` one capture at a time (the last one repeats).
    private static func screens(_ screens: [String]) -> @Sendable ([String]) -> ProcessResult {
        let left = Mutex(screens)
        return { args in
            guard args.first == "capture-pane" else { return ProcessResult(status: 0, stdout: Data(), stderr: Data()) }
            let screen = left.withLock { left in left.count > 1 ? left.removeFirst() : left[0] }
            return ProcessResult(status: 0, stdout: Data(screen.utf8), stderr: Data())
        }
    }

    private static let restored = ClaudeInputBoxTests.box("❯ Write a 400-word essay about tides. No tools.")
    private static let empty = ClaudeInputBoxTests.box("❯ ")

    private func clears(_ calls: [[String]]) -> [[String]] {
        calls.filter { $0.first == "send-keys" && $0.contains("C-u") }
    }

    @Test func thePromptPutBackAfterAnInterruptIsCleared() async throws {
        let lines = LogRecorder()
        // The interrupt check's look, then the clear's: restored, then empty.
        let h = try EngineHarness(
            respond: Self.screens([Self.restored, Self.restored, Self.empty]), log: lines.record,
            dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        #expect(await h.engine.handle(.interrupt(sessionId: "s-1")).isEmpty)
        #expect(await eventually { (try? h.session()?.status) == .idle })
        #expect(clears(h.runner.calls) == [["send-keys", "-t", "=demo-s1:", "C-u", "C-u"]])
        #expect(lines.all.contains { $0.contains("cleared the prompt Claude put back") })
    }

    @Test func aLongPromptIsClearedOverSeveralRounds() async throws {
        let wrapped = ClaudeInputBoxTests.box("❯ first row of a long prompt", "  second row", "  third row")
        let fewer = ClaudeInputBoxTests.box("❯ first row of a long prompt")
        let h = try EngineHarness(respond: Self.screens([wrapped, wrapped, fewer, Self.empty]), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.checkInterrupted(try #require(h.session()))
        #expect(clears(h.runner.calls).map { $0.count - 3 } == [6, 2])
        #expect(try h.session()?.status == .idle)
    }

    @Test(arguments: [
        // Nothing in the box.
        [InterruptClearsTheInputTests.empty],
        // A dialog came up: never typed into.
        [InterruptClearsTheInputTests.restored, DialogScreens.permission],
    ])
    func nothingIsPressedWhenTheBoxIsEmptyOrADialogShows(_ screens: [String]) async throws {
        let h = try EngineHarness(respond: Self.screens(screens), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.checkInterrupted(try #require(h.session()))
        #expect(clears(h.runner.calls).isEmpty)
    }

    @Test func textThatDoesNotGoAwayIsPressedOnce() async throws {
        // A suggestion Claude draws in the box looks like text and stays: one round, no loop.
        let suggestion = ClaudeInputBoxTests.box("❯ Try \"fix typecheck errors\"")
        let h = try EngineHarness(respond: Self.screens([suggestion]), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.checkInterrupted(try #require(h.session()))
        #expect(clears(h.runner.calls).count == 1)
        #expect(try h.session()?.status == .idle)
    }

    @Test func aBoxThatNeverEmptiesStopsAfterTheLastRound() async throws {
        let counter = Mutex(0)
        let h = try EngineHarness(
            respond: { args in
                guard args.first == "capture-pane" else { return ProcessResult(status: 0, stdout: Data(), stderr: Data()) }
                let n = counter.withLock { $0 += 1; return $0 }
                return ProcessResult(status: 0, stdout: Data(ClaudeInputBoxTests.box("❯ text \(n)").utf8), stderr: Data())
            },
            dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.checkInterrupted(try #require(h.session()))
        #expect(clears(h.runner.calls).count == ClaudeInputBox.maxRounds)
    }

    @Test func aFailedClearIsOnlyLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(
            respond: { args in
                switch args.first {
                case "capture-pane": ProcessResult(status: 0, stdout: Data(Self.restored.utf8), stderr: Data())
                case "send-keys": ProcessResult(status: 1, stdout: Data(), stderr: Data("gone".utf8))
                default: ProcessResult(status: 0, stdout: Data(), stderr: Data())
                }
            },
            log: lines.record, dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        await h.engine.checkInterrupted(try #require(h.session()))
        #expect(lines.all.contains { $0.contains("could not clear the input") })
        #expect(try h.session()?.status == .idle)
    }
}
