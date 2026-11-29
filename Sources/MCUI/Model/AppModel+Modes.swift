import Foundation
import MCProtocol

/// A permission mode switch sent to the host and not yet confirmed: the chip shows `to`
/// until the session's update reports it, and `from` again if the host refuses.
public struct ModeChange: Equatable, Sendable {
    public let from: PermissionMode
    public let to: PermissionMode
}

/// What each structured session offers (`sessionCatalog`) and the composer's permission
/// mode: ⇧⇥ moves to the next mode the catalog lists, wrapping, as in the agents' TUIs.
/// The chip changes in the same model update that sends `setSessionMode`, so the switch
/// feels instant; an error reply puts it back. "Allow everything" is never one keypress
/// away: cycling into it, or choosing it, asks first (`pendingBypassConfirmation`).
extension AppModel {
    // MARK: Catalog

    /// A session's latest catalog; one naming a session this client does not know is dropped.
    func applyCatalog(_ catalog: SessionCatalog) {
        guard sessions.contains(where: { $0.id == catalog.sessionId }) else { return }
        catalogs = catalogs.applying(catalog)
    }

    public func catalog(for sessionId: String) -> SessionCatalog? {
        catalogs.catalog(for: sessionId)
    }

    /// The model menu's rows: the catalog's models when the session reports them, else the
    /// agent's (a session the host drives through its terminal).
    public func menuModels(for session: SessionRowModel) -> [AgentModelOption] {
        guard let models = catalog(for: session.id)?.models, !models.isEmpty else {
            return lifecycle(for: session).models
        }
        return models
    }

    /// The menu lists the session's own models, which apply without a restart.
    public func modelsComeFromCatalog(for session: SessionRowModel) -> Bool {
        catalog(for: session.id)?.models.isEmpty == false
    }

    // MARK: Modes

    /// The mode the chip shows: the switch in flight, else the host's.
    public func permissionMode(for sessionId: String) -> PermissionMode? {
        modeChanges[sessionId]?.to ?? sessions.first { $0.id == sessionId }?.permissionMode
    }

    /// The mode chip of a shown session: the switch in flight, else the session's.
    public func chipMode(for session: SessionRowModel) -> PermissionMode {
        modeChanges[session.id]?.to ?? session.permissionMode
    }

    /// ⇧⇥ does something here: a live link and a catalog with more than one mode.
    public func canCycleMode(sessionId: String) -> Bool {
        connection == .connected && (catalog(for: sessionId)?.modes.count ?? 0) > 1
    }

    /// ⇧⇥: the next mode the catalog lists after the shown one, wrapping (the first when the
    /// shown one is not listed). Pressed again while "Allow everything" waits for a yes, it
    /// moves past it.
    public func cycleMode(sessionId: String) {
        guard let shown = permissionMode(for: sessionId), let modes = catalog(for: sessionId)?.modes,
              connection == .connected, modes.count > 1 else { return }
        let from = pendingBypassConfirmation == sessionId ? PermissionMode.bypass : shown
        pendingBypassConfirmation = nil
        let next = modes.firstIndex(of: from).map { modes[($0 + 1) % modes.count] } ?? modes[0]
        setMode(next, sessionId: sessionId)
    }

    /// Switches the session to `mode`, if its catalog offers it. "Allow everything" only
    /// asks (`confirmBypass` sends it).
    public func setMode(_ mode: PermissionMode, sessionId: String) {
        guard let from = confirmedMode(switchingTo: mode, sessionId: sessionId) else { return }
        guard mode != .bypass else {
            pendingBypassConfirmation = sessionId
            return
        }
        sendMode(mode, from: from, sessionId: sessionId)
    }

    /// The user said yes to "Allow everything".
    public func confirmBypass() {
        guard let sessionId = pendingBypassConfirmation else { return }
        pendingBypassConfirmation = nil
        guard let from = confirmedMode(switchingTo: .bypass, sessionId: sessionId) else { return }
        sendMode(.bypass, from: from, sessionId: sessionId)
    }

    public func cancelBypass() {
        pendingBypassConfirmation = nil
    }

    /// The mode the host last confirmed, when the session can switch to `mode` now: a live
    /// link, a catalog that offers it, and not the mode already shown.
    private func confirmedMode(switchingTo mode: PermissionMode, sessionId: String) -> PermissionMode? {
        guard let shown = permissionMode(for: sessionId), connection == .connected,
              catalog(for: sessionId)?.modes.contains(mode) == true, mode != shown else { return nil }
        return modeChanges[sessionId]?.from ?? shown
    }

    /// The chip moves first, then the message goes: one model update.
    private func sendMode(_ mode: PermissionMode, from: PermissionMode, sessionId: String) {
        modeChanges[sessionId] = ModeChange(from: from, to: mode)
        onSend(.setSessionMode(sessionId: sessionId, mode: mode))
    }

    // MARK: Host answers

    /// The host refused something. `error` names no request, so every switch in flight
    /// goes back to what the host last confirmed; one it did apply arrives with the
    /// session's next update anyway.
    func revertModeChanges() {
        if !modeChanges.isEmpty {
            modeChanges = [:]
        }
    }

    /// After the sessions change: a switch the session now reports is done, and the
    /// catalogs, switches and question of sessions that went go with them.
    func reconcileModes(live: Set<String>) {
        let open = modeChanges.filter { change in
            live.contains(change.key) && sessions.first { $0.id == change.key }?.permissionMode != change.value.to
        }
        if open != modeChanges {
            modeChanges = open
        }
        let kept = catalogs.keeping(live.contains)
        if kept != catalogs {
            catalogs = kept
        }
        if let waiting = pendingBypassConfirmation, !live.contains(waiting) {
            pendingBypassConfirmation = nil
        }
    }
}
