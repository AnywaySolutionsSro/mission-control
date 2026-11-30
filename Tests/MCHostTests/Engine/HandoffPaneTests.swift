import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Nothing types into a session's tmux pane or reads its screen any more. A window named
/// like a session is the user's terminal (a hand-off) or does not exist: no request may
/// touch it, and what the terminal engine's handlers did is refused with a code.
@Suite struct HandoffPaneTests {
    /// tmux calls that type into a pane or read one.
    static let paneVerbs: Set<String> = [
        "send-keys", "capture-pane", "load-buffer", "paste-buffer", "copy-mode", "display-message", "respawn-pane",
        "set-option", "kill-session",
    ]

    private func session(_ h: LifecycleHarness, drive: SessionDrive?, agent: AgentKind = .claude) async throws -> SessionInfo {
        let session = try await h.addSession(agent: agent).with(drive: drive)
        try h.store.upsert(session)
        // Its window is there, as for a session open in a terminal.
        h.tmux.setLive([session.name])
        return session
    }

    private func touched(_ h: LifecycleHarness) -> [[String]] {
        h.tmux.calls.filter { Self.paneVerbs.contains($0.first ?? "") }
    }

    @Test(arguments: [SessionDrive.terminal, .structured, nil])
    func nothingIsTypedIntoOrReadFromASessionsWindow(drive: SessionDrive?) async throws {
        let h = try LifecycleHarness()
        defer { h.cleanup() }
        let session = try await session(h, drive: drive)
        let unavailable: [ServerMessage] = [.error(HostEngine.structuredUnavailable)]
        // An interrupt goes to a live agent's driver. A session in a terminal is the user's
        // window; any other without an agent has no turn: nothing is done, and the answer says so.
        #expect(await h.engine.handle(.interrupt(sessionId: session.id))
            == [.error(drive == .terminal ? HostEngine.inTerminalReason : HostEngine.noTurnReason)])
        // The terminal engine's "send now", trust answer and typed sign-in code: refused with a code.
        #expect(await h.engine.handle(.sendNow(sessionId: session.id, text: "hello there")) == unavailable)
        #expect(await h.engine.handle(.sendNow(sessionId: session.id, text: "")) == unavailable)
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true)) == unavailable)
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: "nobody", trust: false)) == unavailable)
        #expect(await h.engine.handle(.submitLoginCode(agent: .claude, code: "abcdefgh")) == unavailable)
        #expect(HostErrorCode(hostText: HostEngine.structuredUnavailable) == .unavailable)
        // Messages, restart and model changes: refused in a terminal. Any other session's go
        // to its driver (task I3, covered there), never to a pane: a message stands for them
        // here, since the scripted agent answers no settings change and would only time out.
        let messages: [ClientMessage] = drive == .terminal ? [
            .sendText(sessionId: session.id, text: "hello there"), .restartSession(sessionId: session.id),
            .setSessionModel(sessionId: session.id, model: nil, effort: "high"),
            .setSessionModel(sessionId: session.id, model: "opus", effort: nil),
        ] : [.sendText(sessionId: session.id, text: "hello there")]
        for message in messages {
            let reply = await h.engine.handle(message)
            if drive == .terminal { #expect(reply == [.error(HostEngine.inTerminalReason)]) }
        }
        // The sign-in links read no pane (I5), nor does the lifecycle's tick.
        let port = SessionPort(sessionId: session.id, port: 8_976, processName: "node", address: .loopbackV4)
        _ = await h.engine.signInLinks(sessionId: session.id, ports: [port])
        await h.engine.lifecycleTick()
        #expect(touched(h) == [])
    }

    /// Every session has a drive since migration 18. One stored without (a dev build in
    /// between) reads as structured: its agent starts through a driver on its next input.
    @Test func aSessionStoredWithoutADriveReadsAsStructured() async throws {
        let h = try LifecycleHarness()
        defer { h.cleanup() }
        let session = try await session(h, drive: nil)
        #expect(session.drive == nil)
        #expect(try h.store.sessions().map(\.drive) == [.structured])
        // A session nobody has is its handler's to answer.
        #expect(await h.engine.handle(.interrupt(sessionId: "nobody")) == [.error(HostErrorText.unknownSession)])
    }

    @Test func theRefusalsHaveCodes() {
        #expect(HostErrorCode(hostText: HostEngine.inTerminalReason) == .refused)
        #expect(HostErrorCode(hostText: HandoffRefusal.working.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.busy.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.stillDriven.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.alreadyOpen.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.agentMissing.reason) == .unavailable)
        #expect(HostErrorCode(hostText: HandoffRefusal.noConversation.reason) == .refused)
        #expect(HostErrorCode(hostText: HandoffRefusal.notStopped.reason) == .failed)
        #expect(HostErrorCode(hostText: HandoffRefusal.terminal.reason) == .failed)
        #expect(HostErrorCode(hostText: HandoffRefusal.stillRunning.reason) == .failed)
        #expect(HostErrorCode(hostText: HandoffRefusal.ended.reason) == .unknownSession)
        #expect(HostErrorCode(hostText: HandoffRefusal.launch.reason) == .storeFailure)
        #expect(HostErrorCode(hostText: HandoffRefusal.unknownSession.reason) == .unknownSession)
        #expect(HostErrorCode(hostText: HandoffRefusal.store.reason) == .storeFailure)
    }
}
