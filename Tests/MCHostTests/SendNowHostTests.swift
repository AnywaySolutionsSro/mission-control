import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// "Send now" (W3-NOW): Claude Code's `chat:sendNow`, pressed as `Ctrl+X Ctrl+S`, the
/// binding that works without extended keys (tmux). Its `Ctrl+Enter` binding arrives
/// through tmux as a plain `Enter`, which only queues.
@Suite struct TmuxSendNowTests {
    @Test func theChordIsCtrlXCtrlSInOneCall() {
        #expect(TmuxKey.sendNow.map(\.rawValue) == ["C-x", "C-s"])
    }

    @Test func textIsTypedThenTheChordReplacesEnter() async throws {
        let recorder = InputRecorder()
        try await recorder.controller().sendNow(name: "s1", text: "stop and fix the test")
        #expect(recorder.entries == [
            .call(["send-keys", "-t", "=s1:", "-l", "--", "stop and fix the test"], stdin: nil),
            .sleep(.milliseconds(500)),
            .call(["send-keys", "-t", "=s1:", "C-x", "C-s"], stdin: nil),
        ])
    }

    @Test func severalLinesArePastedFirst() async throws {
        let recorder = InputRecorder()
        try await recorder.controller().sendNow(name: "s1", text: "a\nb")
        #expect(recorder.calls == [
            ["load-buffer", "-b", "mc-buf-1", "-"],
            ["paste-buffer", "-p", "-d", "-b", "mc-buf-1", "-t", "=s1:"],
            ["send-keys", "-t", "=s1:", "C-x", "C-s"],
        ])
    }

    /// An empty draft: Claude Code sends what is already queued.
    @Test func emptyTextPressesOnlyTheChord() async throws {
        let recorder = InputRecorder()
        try await recorder.controller().sendNow(name: "s1", text: "")
        #expect(recorder.entries == [.call(["send-keys", "-t", "=s1:", "C-x", "C-s"], stdin: nil)])
    }

    @Test func anInvalidNameIsRefused() async {
        let recorder = InputRecorder()
        await #expect(throws: TmuxError.invalidSessionName("a b")) {
            try await recorder.controller().sendNow(name: "a b", text: "x")
        }
        #expect(recorder.calls.isEmpty)
    }
}

@Suite struct HostSendNowTests {
    @Test func claudeGetsTheTextAndTheChord() async throws {
        try await withHarness { h in
            let session = try h.addSession(status: .working)
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "stop")).isEmpty)
            #expect(h.runner.calls == [
                ["send-keys", "-t", "=\(session.name):", "-l", "--", "stop"],
                ["send-keys", "-t", "=\(session.name):", "C-x", "C-s"],
            ])
            #expect(try h.session()?.status == .working)
        }
    }

    @Test func anEmptyDraftSendsWhatIsQueued() async throws {
        try await withHarness { h in
            let session = try h.addSession(status: .working)
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "")).isEmpty)
            #expect(h.runner.calls == [["send-keys", "-t", "=\(session.name):", "C-x", "C-s"]])
        }
    }

    /// Codex has no such key: its text goes as an ordinary message.
    @Test func codexGetsAnOrdinarySend() async throws {
        try await withHarness { h in
            let session = try h.addSession(status: .working, agent: .codex)
            await h.engine.noteHook(from: "s-1")
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "go")).isEmpty)
            #expect(h.runner.calls == [
                ["send-keys", "-t", "=\(session.name):", "-l", "--", "go"],
                ["send-keys", "-t", "=\(session.name):", "Enter"],
            ])
        }
    }

    /// An empty "send now" to Codex would be a bare Enter, which could answer a dialog.
    @Test func codexWithAnEmptyDraftGetsNothing() async throws {
        try await withHarness { h in
            try h.addSession(status: .idle, agent: .codex)
            await h.engine.noteHook(from: "s-1")
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "")).isEmpty)
            #expect(h.runner.calls.isEmpty)
            #expect(try h.session()?.status == .idle)
        }
    }

    /// Before its first hook a Codex session may show a dialog: typing is refused.
    @Test func aCodexSessionThatNeedsTheTerminalIsRefused() async throws {
        try await withHarness { h in
            try h.addSession(agent: .codex)
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "go")) == [.error("session needs the terminal")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func anIdleClaudeSessionStartsWorking() async throws {
        try await withHarness { h in
            try h.addSession(status: .idle)
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "go")).isEmpty)
            #expect(try h.session()?.status == .working)
        }
    }

    @Test(arguments: ["hi\u{0000}", "\u{1B}[2J", "x\u{90}y"])
    func controlCharactersAreRefused(_ text: String) async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: text)) == [.error("invalid characters")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func longTextIsRefused() async throws {
        try await withHarness { h in
            try h.addSession()
            let over = String(repeating: "t", count: HostEngine.maxTextBytes + 1)
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: over)) == [.error("text too long")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func anUnknownSessionIsRefused() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.sendNow(sessionId: "x", text: "t")) == [.error("unknown session")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func aTmuxFailureIsReportedAndLeavesTheStatus() async throws {
        try await withHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data()) }) { h in
            try h.addSession(status: .idle)
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "t")) == [.error("tmux failed")])
            #expect(try h.session()?.status == .idle)
        }
    }

    /// Line breaks are normalized as for `sendText` (a CR would otherwise mean paste).
    @Test func lineBreaksAreNormalized() async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.handle(.sendNow(sessionId: "s-1", text: "a\r\nb")).isEmpty)
            #expect(h.runner.calls.first?.first == "load-buffer")
        }
    }
}
