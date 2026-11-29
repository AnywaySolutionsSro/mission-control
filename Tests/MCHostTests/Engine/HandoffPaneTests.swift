import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The old engine's handlers type into a session's tmux pane and read its screen. A window
/// named like a driven session is the user's terminal (a hand-off) or does not exist: none
/// of those handlers may touch it.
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

    @Test(arguments: [SessionDrive.terminal, .structured])
    func nothingIsTypedIntoOrReadFromADrivenSessionsWindow(drive: SessionDrive) async throws {
        let h = try LifecycleHarness()
        defer { h.cleanup() }
        let session = try await session(h, drive: drive)
        let refusal: [ServerMessage] = [.error(drive == .terminal ? HostEngine.inTerminalReason : HostEngine.structuredUnavailable)]
        // The interrupt's Escape, and the look at the screen and the cleared input after it.
        // A driven session with no agent has no turn: nothing is done, and the answer says so.
        #expect(await h.engine.handle(.interrupt(sessionId: session.id))
            == (drive == .terminal ? refusal : [.error(HostEngine.noTurnReason)]))
        // "Send now" types into a pane: refused.
        #expect(await h.engine.handle(.sendNow(sessionId: session.id, text: "hello there")) == refusal)
        #expect(await h.engine.handle(.sendNow(sessionId: session.id, text: "")) == refusal)
        // Messages, restart and model changes: refused in a terminal; a driven session's go
        // to its driver (task I3), never to a pane.
        let messages: [ClientMessage] = [
            .sendText(sessionId: session.id, text: "hello there"), .restartSession(sessionId: session.id),
            .setSessionModel(sessionId: session.id, model: nil, effort: "high"),
            .setSessionModel(sessionId: session.id, model: "opus", effort: nil),
        ]
        for message in messages {
            let reply = await h.engine.handle(message)
            if drive == .terminal { #expect(reply == [.error(HostEngine.inTerminalReason)]) }
        }
        // A trust answer is a typed key.
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true)) == refusal)
        // The sign-in scan reads every session's screen; the sign-in links read none (I5).
        let lifecycle = try #require(await h.engine.lifecycle)
        await h.engine.scanForSignInErrors(lifecycle)
        let port = SessionPort(sessionId: session.id, port: 8_976, processName: "node", address: .loopbackV4)
        _ = await h.engine.signInLinks(sessionId: session.id, ports: [port])
        // The stall check looks at screens too.
        await h.engine.checkStalledSessions()
        #expect(touched(h) == [])
    }

    @Test func aSessionOfTheOldEngineIsStillTypedInto() async throws {
        let h = try LifecycleHarness()
        defer { h.cleanup() }
        let session = try await session(h, drive: nil)
        let lifecycle = try #require(await h.engine.lifecycle)
        await h.engine.scanForSignInErrors(lifecycle)
        let port = SessionPort(sessionId: session.id, port: 8_976, processName: "node", address: .loopbackV4)
        _ = await h.engine.signInLinks(sessionId: session.id, ports: [port])
        // The sign-in scan reads its screen; the sign-in links come from recent output, no pane.
        #expect(touched(h).filter { $0.first == "capture-pane" }.count == 1)
        // A session nobody has is its handler's to answer.
        #expect(await h.engine.handle(.interrupt(sessionId: "nobody")) == [.error(HostErrorText.unknownSession)])
    }

    @Test func theRefusalsHaveCodes() {
        #expect(HostErrorCode(hostText: HostEngine.inTerminalReason) == .refused)
        #expect(HostErrorCode(hostText: HandoffRefusal.working.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.busy.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.stillDriven.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.alreadyOpen.reason) == .busy)
        #expect(HostErrorCode(hostText: HandoffRefusal.notDriven.reason) == .unavailable)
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
