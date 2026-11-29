import Foundation
import MCProtocol

/// Switching a session's permission mode (`setSessionMode`, spec §4.4, R3 as amended in §13).
///
/// - A switch that widens what the agent may do needs a laptop's presence proof
///   (`presenceStatement`); a switch to a narrower mode does not.
/// - A live agent is told at once (`AgentSession.apply`). Claude cannot enter bypass unless it
///   was launched in it: the agent is started again on its conversation, in bypass.
/// - A session without a live agent only stores the mode: its next launch runs in it.
/// - Every refusal names the session, so the client puts back exactly that switch.
extension HostEngine {
    func setSessionMode(_ mode: PermissionMode, of sessionId: String) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(Self.modeRefusal(HostErrorText.storeFailure, sessionId: sessionId))]
        }
        guard let session = found else { return [.error(HostErrorText.unknownSession)] }
        if let reason = Self.driveRefusal(for: session) { return [.error(Self.modeRefusal(reason, sessionId: session.id))] }
        guard mode != session.permissionMode else { return [] }
        // One switch per session at a time: the presence check above saw the mode a second
        // switch would otherwise change under it.
        guard compose.modeSwitches.insert(session.id).inserted else {
            return [.error(Self.modeRefusal(Self.busyReason, sessionId: session.id))]
        }
        defer { compose.modeSwitches.remove(session.id) }
        do throws(ModeFailure) {
            try await switchMode(of: session, to: mode)
        } catch {
            switch error {
            case .agent(let failure):
                log("host: switching the mode of session \(session.id) failed (\(failure.logWord))")
                return [.error(Self.modeRefusal(failure.message, sessionId: session.id))]
            case .refused(let reason):
                return [.error(Self.modeRefusal(reason, sessionId: session.id))]
            }
        }
        return []
    }

    /// Why a switch did not happen: the agent's failure, or the host's own reason.
    enum ModeFailure: Error {
        case agent(AgentFailure), refused(String)
    }

    /// A refused switch, with the session it names: a client that reads errors as text puts
    /// back the switch of the session the text names (`AppModel.revertModeChanges`).
    static func modeRefusal(_ reason: String, sessionId: String) -> String {
        reason + " (session " + sessionId + ")"
    }

    /// The mode is stored only once the agent took it (or there is no agent to tell).
    private func switchMode(of session: SessionInfo, to mode: PermissionMode) async throws(ModeFailure) {
        guard let driver = registry.session(session.id) else { return try storeMode(mode, of: session.id, applied: false) }
        do throws(AgentFailure) {
            try await driver.apply(.mode(mode))
        } catch .unsupported(let reason) where session.agent == .claude && mode == .bypass {
            return try await restartInBypass(session, because: reason)
        } catch {
            throw .agent(error)
        }
        try storeMode(mode, of: session.id, applied: true)
    }

    /// Claude enters bypass only from its launch: between turns, the agent starts again on
    /// its conversation, in bypass, and the mode is stored once it is running.
    private func restartInBypass(_ session: SessionInfo, because reason: String) async throws(ModeFailure) {
        guard session.status != .working, session.status != .waitingOnMe else { throw .refused(Self.notBetweenTurns) }
        log("host: session \(session.id) starts again to enter bypass (\(reason))")
        // An agent whose stop is not proven may run on in its old mode: nothing is stored.
        guard await stopAgent(of: session.id) else { throw .agent(.refused(Self.notStoppedCode)) }
        do throws(AgentFailure) {
            _ = try await ensureRunning(session.with(permissionMode: .bypass))
        } catch {
            throw .agent(error)
        }
        try storeMode(.bypass, of: session.id, applied: true)
    }

    /// Stores and announces `mode` on the session as it is now: read again after the waits,
    /// so nothing else that changed meanwhile (its status, its background work) is undone.
    private func storeMode(_ mode: PermissionMode, of sessionId: String, applied: Bool) throws(ModeFailure) {
        do {
            // A session that was ended meanwhile is not written back.
            guard let fresh = try session(sessionId) else { return }
            let updated = fresh.with(permissionMode: mode).with(backgroundTasks: backgroundTasks[sessionId])
            try store.upsert(updated)
            if applied { drive.agentModes[sessionId] = mode }
            try emit(.sessionUpdated(updated))
        } catch {
            throw .refused(HostErrorText.storeFailure)
        }
        log("host: session \(sessionId) runs in \(mode.rawValue) mode")
    }

    /// The statement a laptop must prove to switch session `sessionId` to `mode`: any switch
    /// that is not to a narrower mode than the session's own. Nil for a narrower one, and for
    /// a session that is not known (the switch is then refused for that). A store that cannot
    /// say the session's mode asks for a proof.
    func modeStatement(_ sessionId: String, _ mode: PermissionMode) -> PresenceStatement? {
        let current: SessionInfo?
        do {
            current = try session(sessionId)
        } catch {
            return .setMode(sessionId: sessionId, mode: mode)
        }
        guard let current, !mode.isNarrower(than: current.permissionMode) else { return nil }
        return .setMode(sessionId: sessionId, mode: mode)
    }
}
