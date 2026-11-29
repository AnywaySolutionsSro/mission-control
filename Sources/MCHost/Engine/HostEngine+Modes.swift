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
        guard session.drive != .terminal else { return [.error(Self.modeRefusal(Self.inTerminalReason, sessionId: session.id))] }
        guard mode != session.permissionMode else { return [] }
        do {
            try await switchMode(of: session, to: mode)
        } catch let failure as AgentFailure {
            log("host: switching the mode of session \(session.id) failed (\(ClaudeSession.code(of: failure)))")
            return [.error(Self.modeRefusal(failure.message, sessionId: session.id))]
        } catch {
            return [.error(Self.modeRefusal(HostErrorText.storeFailure, sessionId: session.id))]
        }
        return []
    }

    /// A refused switch, with the session it names: a client that reads errors as text puts
    /// back the switch of the session the text names (`AppModel.revertModeChanges`).
    static func modeRefusal(_ reason: String, sessionId: String) -> String {
        reason + " (session " + sessionId + ")"
    }

    private func switchMode(of session: SessionInfo, to mode: PermissionMode) async throws {
        let updated = session.with(permissionMode: mode)
        guard let driver = registry.session(session.id) else { return try store(updated) }
        do throws(AgentFailure) {
            try await driver.apply(.mode(mode))
        } catch .unsupported(let reason) where session.agent == .claude && mode == .bypass {
            // Claude enters bypass only from its launch: the agent starts again, in it.
            log("host: session \(session.id) starts again to enter bypass (\(reason))")
            try store(updated)
            await stopAgent(of: session.id)
            _ = try await ensureRunning(updated)
            return
        }
        try store(updated)
    }

    /// Stores and announces the session with its new mode.
    private func store(_ session: SessionInfo) throws {
        try store.upsert(session)
        try emit(.sessionUpdated(session))
        log("host: session \(session.id) runs in \(session.permissionMode.rawValue) mode")
    }

    /// The statement a laptop must prove to switch session `sessionId` to `mode`: any switch
    /// that is not to a narrower mode than the session's own. Nil for a narrower one, and for
    /// a session that is not known (the switch is then refused for that).
    func modeStatement(_ sessionId: String, _ mode: PermissionMode) -> PresenceStatement? {
        guard let current = (try? session(sessionId)) ?? nil else { return nil }
        guard !mode.isNarrower(than: current.permissionMode) else { return nil }
        return .mode(sessionId: sessionId, mode: mode)
    }
}

extension SessionInfo {
    /// The same session in another permission mode.
    func with(permissionMode mode: PermissionMode) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity, task: task, agent: agent,
            permissionMode: mode, needsTerminal: needsTerminal, model: model, contextUsedPercent: contextUsedPercent,
            costUSD: costUSD, trustPrompt: trustPrompt, backgroundTasks: backgroundTasks, title: title, drive: drive,
            restriction: restriction)
    }
}
