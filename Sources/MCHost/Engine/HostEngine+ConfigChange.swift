import Foundation
import MCProtocol

/// The click on a doctor's config change card (spec §15.4): `applyConfigChange` and
/// `undoConfigChange` carry only the message id. The host takes the change from its own
/// message, checks it again (allowlist, hashes, result) and writes it through
/// `ConfigWriter`, with the backup in `<app data>/config-backups`. A laptop's click needs
/// presence (`HostEngine+Presence`).
extension HostEngine {
    static let configChangeUnknown = "Not done: this config change is unknown. Ask the doctor again."
    static let configChangeNoHome = "Not done: the Studio has no home folder to change."
    static let configChangeNoProject = "Not done: the project this change is for is no longer listed."
    static let configChangeApplied = "Already applied. Use Undo to restore the backup."
    static let configChangeUndone = "Already undone."
    static let configChangeNotApplied = "Not undone: this change was never applied."
    static let configChangeBackupFailed = "Not done: the backup could not be written. Nothing was changed."
    static let configChangeExpired = "This change is more than 30 days old and its backup is gone. Ask the doctor again."

    /// Where config changes keep their backups.
    var configBackups: ConfigBackups {
        ConfigBackups(root: paths.root.appendingPathComponent(ConfigBackups.folderName))
    }

    func handleConfigChange(_ message: ClientMessage, writer: ConfigWriter = ConfigWriter()) async -> [ServerMessage] {
        let id: UUID, undo: Bool
        switch message {
        case .applyConfigChange(let messageId, _): (id, undo) = (messageId, false)
        case .undoConfigChange(let messageId, _): (id, undo) = (messageId, true)
        default: return [.error("not a config change")]
        }
        let stored: (files: [ConfigFileChange], backupFolder: String, projectPath: String?)?
        do {
            stored = try supervisor?.configChange(messageId: id)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let stored, let folder = configBackups.folder(named: stored.backupFolder) else { return [.error(Self.configChangeUnknown)] }
        guard !isExpired(stored.backupFolder) else {
            return [.configChangeState(messageId: id, state: .expired), .error(Self.configChangeExpired)]
        }
        let roots: AgentConfigRoots
        switch configRoots(project: stored.projectPath) {
        case .success(let found): roots = found
        case .failure(let refusal): return [.error(refusal.reason)]
        }
        let change = StoredConfigChange(id: id, files: stored.files, folder: folder, roots: roots)
        return undo ? undoConfigChange(change, writer: writer) : applyConfigChange(change, writer: writer)
    }

    /// The home and the change's project, resolved. The project must still be listed.
    private func configRoots(project: String?) -> Result<AgentConfigRoots, ToolRefusal> {
        guard let home = agentHome else { return .failure(ToolRefusal(Self.configChangeNoHome)) }
        let roots = AgentConfigRoots.resolved(home: home, project: project)
        // A project's change needs the project listed and resolved (and so the home).
        if let project, knownProjects()?.contains(where: { $0.path == project }) != true || roots?.project == nil {
            return .failure(ToolRefusal(Self.configChangeNoProject))
        }
        guard let roots else { return .failure(ToolRefusal(Self.configChangeNoHome)) }
        return .success(roots)
    }

    private func applyConfigChange(_ change: StoredConfigChange, writer: ConfigWriter) -> [ServerMessage] {
        if let record = configBackups.manifest(in: change.folder) {
            guard record.messageId == change.id else { return [.error(Self.configChangeUnknown)] }
            return [.configChangeState(messageId: change.id, state: record.undone ? .undone : .applied),
                    .error(record.undone ? Self.configChangeUndone : Self.configChangeApplied)]
        }
        let planned: [PlannedChange]
        do {
            planned = try ConfigChangeReplay.changes(change.files, roots: change.roots)
        } catch {
            return [.error(Self.text(of: error))]
        }
        let backups = configBackups
        backups.prune(now: clock())
        do {
            try writer.apply(planned, backups: backups, folder: change.folder, messageId: change.id, at: clock())
        } catch {
            log("host: a config change was not applied: \(error)")
            return [.error(Self.text(of: error))]
        }
        log("host: applied config change \(change.id) (\(planned.count) files)")
        return [.configChangeState(messageId: change.id, state: .applied)]
    }

    private func undoConfigChange(_ change: StoredConfigChange, writer: ConfigWriter) -> [ServerMessage] {
        let backups = configBackups
        guard let record = backups.manifest(in: change.folder), record.messageId == change.id else {
            return [.error(Self.configChangeNotApplied)]
        }
        guard !record.undone else {
            return [.configChangeState(messageId: change.id, state: .undone), .error(Self.configChangeUndone)]
        }
        do {
            let located = try ConfigChangeReplay.located(change.files, roots: change.roots)
            try writer.undo(located, backups: backups, folder: change.folder)
            try backups.save(ConfigBackups.Manifest(messageId: change.id, appliedAt: record.appliedAt, undone: true), in: change.folder)
        } catch {
            log("host: a config change was not undone: \(error)")
            return [.error(Self.undoText(of: error, folder: change.folder))]
        }
        log("host: undid config change \(change.id)")
        return [.configChangeState(messageId: change.id, state: .undone)]
    }

    /// Whether the change named its backup folder more than `ConfigBackups.keptFor` ago: its
    /// backup is pruned (or soon will be), so it is neither applied nor undone any more.
    func isExpired(_ folderName: String) -> Bool {
        ConfigBackups.date(of: folderName).map { clock().timeIntervalSince($0) > ConfigBackups.keptFor } ?? true
    }

    /// The backup folder as the user finds it: in the app's data folder.
    static func shown(_ folder: URL) -> String {
        "config-backups/" + folder.lastPathComponent + " in Octopod's data folder"
    }

    /// The config change states of the global thread's messages that were applied, undone or
    /// are too old, for a client that just opened the thread.
    func configChangeStates(in replies: [ServerMessage]) -> [ServerMessage] {
        let backups = configBackups
        return replies.flatMap { reply -> [ServerMessage] in
            guard case .supervisorThread(let messages) = reply else { return [] }
            return messages.compactMap { message in
                guard case .configChange(_, let name, _)? = message.action, let folder = backups.folder(named: name) else { return nil }
                if isExpired(name) { return .configChangeState(messageId: message.id, state: .expired) }
                guard let record = backups.manifest(in: folder), record.messageId == message.id else { return nil }
                return .configChangeState(messageId: message.id, state: record.undone ? .undone : .applied)
            }
        }
    }

    // MARK: - Text

    static func text(of failure: ConfigChangeReplay.Failure) -> String {
        switch failure {
        case .changed(let path): "Not done: \(path) changed since the card was drawn. The file changed; ask again."
        case .refused(let refusal): "Not done: " + refusal.text
        }
    }

    static func text(of failure: ConfigWriter.Failure) -> String {
        switch failure {
        case .changedSince(let path): "Not done: \(path) changed since the card was drawn. The file changed; ask again."
        case .backupFailed: configChangeBackupFailed
        case .writeFailed(let path): "Not done: \(path) could not be written. Every file is as it was."
        }
    }

    private static func undoText(of error: any Error, folder: URL) -> String {
        switch error {
        case let failure as ConfigChangeReplay.Failure: text(of: failure).replacingOccurrences(of: "Not done", with: "Not undone")
        case ConfigWriter.Failure.changedSince(let paths):
            "Not undone: \(paths) changed since the change was applied, so nothing was restored. Restore by hand from the "
                + "backup (\(shown(folder)))."
        case ConfigWriter.Failure.writeFailed(let path): "Not undone: \(path) could not be written back. Every file is as it was."
        default: "Not undone: the backup could not be read or recorded."
        }
    }
}

/// A change as the host stored it, with where its backup goes and the roots it resolves in.
struct StoredConfigChange: Sendable {
    let id: UUID
    let files: [ConfigFileChange]
    let folder: URL
    let roots: AgentConfigRoots
}
