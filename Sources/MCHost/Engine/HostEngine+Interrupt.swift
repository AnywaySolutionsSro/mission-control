import Foundation
import MCProtocol

/// The user's interrupt and the tool hooks that can arrive outside a turn (review R2 I-1, M-8).
///
/// Claude Code fires no `Stop` after the user interrupts a turn. The turn's end is read from
/// `PostToolUseFailure{is_interrupt: true}` when a tool was running, and otherwise from the
/// pane a moment after the interrupt: without the `esc to interrupt` hint Claude is back at
/// its prompt.
extension HostEngine {
    /// Lines read from the bottom of the pane after an interrupt.
    static let interruptCheckLines = 20

    /// `PostToolUse` and `PostToolUseFailure`. A call the user interrupted ends the turn. Any
    /// other result goes on with the turn, but never wakes an idle session: a background
    /// call (`run_in_background`) can finish after `Stop`.
    func toolFinished(_ envelope: HookEnvelope) {
        if envelope.kind == .postToolUseFailure, envelope.payload["is_interrupt"] == .bool(true) {
            endInterruptedTurn(envelope.sessionId)
            return
        }
        guard ((try? session(envelope.sessionId)) ?? nil)?.status != .idle else { return }
        markWorking(envelope.sessionId)
    }

    /// Sends Escape; for Claude the pane is read once it had time to redraw. Codex panes are
    /// never read here: its screens are not in the dialog table.
    func interrupt(_ session: SessionInfo) async throws {
        try await tmux.interrupt(name: session.name)
        noteActivity(of: session.id)
        guard session.agent != .codex else { return }
        let wait = dialogTiming.interruptSettle
        Task {
            try? await Task.sleep(for: wait)
            await self.checkInterrupted(session)
        }
    }

    /// A working session whose pane no longer shows Claude at work is idle.
    func checkInterrupted(_ session: SessionInfo) async {
        let screen: String
        do {
            screen = try await tmux.capture(name: session.name, lines: Self.interruptCheckLines)
        } catch {
            log("host: could not read the screen of session \(session.id) after the interrupt: \(error)")
            return
        }
        guard !PaneScreen(screen).looksWorking else { return }
        await clearRestoredPrompt(of: session)
        endInterruptedTurn(session.id)
    }

    /// Empties Claude's input box under the session's keystroke queue (`ClaudeInputBox`):
    /// after an interrupt before Claude answered, it holds the prompt again and the next
    /// message would be appended to it (W4-LIVE B1). A failure is only logged.
    func clearRestoredPrompt(of session: SessionInfo) async {
        do {
            let cleared = try await tmux.withKeyboard(name: session.name) { try await ClaudeInputBox.clear(keyboard: $0) }
            if cleared { log("host: cleared the prompt Claude put back after the interrupt of session \(session.id)") }
        } catch {
            log("host: could not clear the input of session \(session.id) after the interrupt: \(error)")
        }
    }

    /// Only a working session goes idle: one waiting on a decision keeps waiting.
    func endInterruptedTurn(_ sessionId: String) {
        do {
            guard let session = try session(sessionId), session.status == .working else { return }
            try transition(session, to: .idle)
        } catch {
            log("host: updating a session failed: \(error)")
        }
    }
}
