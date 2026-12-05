import Foundation
import MCProtocol

/// The composer's menus for one session (`AppModel.menuChoices(for:)`).
public struct MenuChoices: Equatable, Sendable {
    public let lifecycle: SessionLifecycleModel
    /// The model rows are the session's own: a change applies at once.
    public let modelsFromCatalog: Bool
    /// The effort rows are the current catalog model's.
    public let effortsFromCatalog: Bool
}

/// A permission mode switch sent to the host and not yet confirmed: the chip shows `to`
/// until the session's update reports it, and `from` again if the host refuses.
public struct ModeChange: Equatable, Sendable {
    public let from: PermissionMode
    public let to: PermissionMode
    /// When it was sent: unconfirmed after `AppModel.modeConfirmWindow`, it goes back.
    public let sentAt: Date
}

/// What each structured session offers (`sessionCatalog`) and the composer's permission
/// mode: ⇧⇥ moves to the next mode the catalog lists, wrapping, as in the agents' TUIs.
/// The chip changes in the same model update that sends `setSessionMode`, so the switch
/// feels instant; an error reply puts it back. "Allow everything" is never one keypress
/// away: cycling into it, or choosing it, asks first (`pendingBypassConfirmation`).
extension AppModel {
    /// How long a mode switch may go unconfirmed before the chip goes back.
    public static let modeConfirmWindow: TimeInterval = 5

    // MARK: Catalog

    /// A session's latest catalog; one naming a session this client does not know is dropped.
    func applyCatalog(_ catalog: SessionCatalog) {
        guard sessions.contains(where: { $0.id == catalog.sessionId }) else { return }
        catalogs = catalogs.applying(catalog)
        followCatalogServers(catalog)
    }

    public func catalog(for sessionId: String) -> SessionCatalog? {
        catalogs.catalog(for: sessionId)
    }

    /// The composer's model and effort menus for a session. With a catalog that lists
    /// models, the rows are the catalog's, the current model is named by its catalog id
    /// (matched by id or label), and the efforts are that model's. Otherwise the agent's,
    /// as `lifecycle(for:)` reports them (a session the host drives through its terminal).
    public func menuChoices(for session: SessionRowModel) -> MenuChoices {
        let base = lifecycle(for: session)
        guard let models = catalog(for: session.id)?.models, !models.isEmpty else {
            return MenuChoices(lifecycle: base, modelsFromCatalog: false, effortsFromCatalog: false)
        }
        let current = base.model.flatMap { name in
            models.first { $0.id == name || $0.label.caseInsensitiveCompare(name) == .orderedSame }
        }
        let lifecycle = SessionLifecycleModel(
            agent: base.agent, modelLabel: current?.label ?? base.modelLabel, model: current?.id ?? base.model,
            effort: base.effort, models: models, efforts: current?.efforts ?? base.efforts, pending: base.pending,
            isBusy: base.isBusy, restartAvailable: base.restartAvailable, needsLogin: base.needsLogin,
            isSettled: base.isSettled, isKnown: base.isKnown, takesChangesMidTurn: true)
        return MenuChoices(lifecycle: lifecycle, modelsFromCatalog: true, effortsFromCatalog: current != nil)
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

    /// The chip's mode was narrowed while the turn runs: it applies from the next turn.
    public func modeAppliesNextTurn(for session: SessionRowModel) -> Bool {
        nextTurnModes[session.id].map { $0 == chipMode(for: session) } ?? false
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

    /// The chip moves first, then the message goes: one model update. A switch that lets
    /// the agent do more is signed from a laptop; a declined signature puts the chip back.
    private func sendMode(_ mode: PermissionMode, from: PermissionMode, sessionId: String) {
        modeChanges[sessionId] = ModeChange(from: from, to: mode, sentAt: clock())
        let midTurn = sessions.first { $0.id == sessionId }?.status == .working
        nextTurnModes[sessionId] = midTurn && mode.isNarrower(than: from) ? mode : nil
        guard !mode.isNarrower(than: from) else {
            onSend(.setSessionMode(sessionId: sessionId, mode: mode))
            return
        }
        sendProven(.setMode(sessionId: sessionId, mode: mode), reason: Self.modeReason, declined: { [self] in
            revertModeChange(of: sessionId)
        }) { proof in
            .setSessionMode(sessionId: sessionId, mode: mode, proof: proof)
        }
    }

    // MARK: Host answers

    /// The host refused something. Only a switch whose session the error names goes back
    /// to what the host last confirmed; an error that names none reverts none.
    func revertModeChanges(namedIn text: String) {
        let kept = modeChanges.filter { !text.contains($0.key) }
        if kept != modeChanges {
            modeChanges = kept
        }
    }

    /// The host refused the switch of `sessionId` (a structured error answering its
    /// `setSessionMode`): only that chip goes back to what the host last confirmed.
    func revertModeChange(of sessionId: String) {
        if modeChanges[sessionId] != nil {
            modeChanges[sessionId] = nil
        }
    }

    /// The link dropped, or a snapshot replaced what the client knew: a switch still in
    /// flight may have been lost, so the chip shows what the host reports.
    func dropModeChanges() {
        if !modeChanges.isEmpty {
            modeChanges = [:]
        }
    }

    /// The backstop for a refusal that names no session (or never comes): a switch the
    /// session has not reported within `modeConfirmWindow` goes back (`tick`).
    func expireModeChanges() {
        let now = clock()
        let open = modeChanges.filter { now.timeIntervalSince($0.value.sentAt) < Self.modeConfirmWindow }
        if open != modeChanges {
            modeChanges = open
        }
    }

    /// After the sessions change: a switch the session now reports is done, and the
    /// catalogs, switches and question of sessions that went go with them.
    func reconcileModes(live: Set<String>) {
        // A turn that ended (or a session that went) takes its next-turn note with it.
        let waiting = nextTurnModes.filter { entry in sessions.first { $0.id == entry.key }?.status == .working }
        if waiting != nextTurnModes {
            nextTurnModes = waiting
        }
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
