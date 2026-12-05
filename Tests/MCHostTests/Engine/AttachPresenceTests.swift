import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// SEC1 I1: `mc-relay` attaches a laptop to a Studio terminal only after the host allowed it:
/// a fresh proof for exactly that window, spent once, and a window Octopod opened itself.
@Suite(.timeLimit(.minutes(5))) struct AttachPresenceTests {
    private func laptop(_ key: LaptopKey) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setPresence(.remote(key: key.raw))
        return outbox
    }

    private func ask(_ t: HandoffHarness, _ window: String, _ proof: PresenceProof?, client: ClientOutbox?) async -> [ServerMessage] {
        await t.engine.handle(.authorizeAttach(window: window, proof: proof), client: client)
    }

    @Test func theSignInWindowNeedsAProofForItAndOnlyWhileOpen() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let key = LaptopKey()
        let client = laptop(key)
        let now = t.h.clock.now
        let window = "login-claude"
        // Not open yet: refused even with a proof.
        #expect(await ask(t, window, try key.proof(.attach(window: window), at: now), client: client)
            == [.attachAuthorized(window: window, allowed: false)])
        _ = try await t.engine.openSignInTerminal(.claude)
        // A copied key: no proof, a proof for another window, a proof of another kind.
        #expect(await ask(t, window, nil, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        #expect(await ask(t, window, try key.proof(.attach(window: "login-codex"), at: now), client: client)
            == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(await ask(t, window, try key.proof(.signIn(agent: .claude), at: now), client: client)
            == [.error(PresenceGate.Refusal.invalid.message)])
        let proof = try key.proof(.attach(window: window), at: now.addingTimeInterval(1))
        #expect(await ask(t, window, proof, client: client) == [.attachAuthorized(window: window, allowed: true)])
        // Once only.
        #expect(await ask(t, window, proof, client: client) == [.error(PresenceGate.Refusal.replayed.message)])
        // A laptop without an approval key never attaches.
        let unenrolled = ClientOutbox()
        unenrolled.setPresence(.remote(key: nil))
        #expect(await ask(t, window, try key.proof(.attach(window: window), at: now.addingTimeInterval(2)), client: unenrolled)
            == [.error(PresenceGate.Refusal.notEnrolled.message)])
        // Codex's name is no window Octopod opens.
        #expect(await ask(t, "login-codex", nil, client: nil) == [.attachAuthorized(window: "login-codex", allowed: false)])
    }

    @Test func aSessionsWindowIsAllowedOnlyWhileTheSessionIsInATerminal() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        let window = session.name
        // Driven by Octopod, not in a terminal: no window to attach to.
        #expect(await ask(t, window, nil, client: nil) == [.attachAuthorized(window: window, allowed: false)])
        _ = await t.open(session.id)
        #expect(await eventually { t.drive(session.id) == .terminal })
        #expect(await ask(t, window, nil, client: nil) == [.attachAuthorized(window: window, allowed: true)])
        // tmux cannot say: refused.
        t.tmux.set { $0.failing = ["list-sessions"] }
        #expect(await ask(t, window, nil, client: nil) == [.attachAuthorized(window: window, allowed: false)])
        t.tmux.set { $0.failing = [] }
        // The window went away: refused.
        t.tmux.set { $0.windows = [] }
        #expect(await ask(t, window, nil, client: nil) == [.attachAuthorized(window: window, allowed: false)])
        // Names Octopod never opened, and names no session has.
        for name in ["", String(repeating: "a", count: HostEngine.maxSessionIdBytes + 1), "someone-elses"] {
            #expect(await ask(t, name, nil, client: nil) == [.attachAuthorized(window: name, allowed: false)])
        }
    }
}
