import Foundation
import MCProtocol

/// Adding and removing the Studio's project sources (W4-ROOTS). Either changes what
/// sessions and the supervisor can reach, so from a laptop each is signed with its approval
/// key first (Touch ID, `AppModel+Presence`); the host refuses it otherwise. On the Studio,
/// Settings is behind the app lock like every other security setting.
extension AppModel {
    static let sourcesOfflineMessage = "Not connected to the Studio: try again once it is back."
    static let addSourceReason = "add a project source on the Studio"
    static let removeSourceReason = "remove a project source from the Studio"

    /// Sends the add flow's source, once the Studio's preview allows it.
    public func addProjectSource() {
        guard connection == .connected else {
            projectSources.submitFailed(Self.sourcesOfflineMessage)
            return
        }
        guard let request = projectSources.submission() else { return }
        let statement = PresenceStatement.addSource(path: request.path, kind: request.kind, depth: request.depth)
        sendProven(statement, reason: Self.addSourceReason) { proof in
            .addProjectSource(
                path: request.path, kind: request.kind, depth: request.depth, confirmHome: request.confirmHome,
                proof: proof)
        }
    }

    /// Removes a source after a short grace: confirmed first (Touch ID on a laptop), it
    /// leaves the list at once and is sent when its Undo toast goes. Undo puts it back and
    /// sends nothing.
    public func removeProjectSource(_ path: String) {
        guard connection == .connected else {
            projectSources.submitFailed(Self.sourcesOfflineMessage)
            return
        }
        prove(.removeSource(path: path), reason: Self.removeSourceReason) { [weak self] proof in
            self?.holdSourceRemoval(path, proof: proof)
        }
    }

    /// After Touch ID: hidden, held behind the Undo toast. The connection may have gone meanwhile.
    func holdSourceRemoval(_ path: String, proof: PresenceProof?) {
        guard connection == .connected else {
            projectSources.submitFailed(Self.sourcesOfflineMessage)
            return
        }
        let sources = projectSources
        sources.hide(path)
        showUndoToast(
            Self.sourceRemovedMessage(path),
            commit: { [weak self] in self?.sendSourceRemoval(path, proof: proof) },
            undo: { sources.unhide(path) })
    }

    /// The toast went: sent now, or put back with the reason when the Studio is out of reach.
    func sendSourceRemoval(_ path: String, proof: PresenceProof?) {
        guard connection == .connected else {
            projectSources.unhide(path)
            projectSources.submitFailed(Self.sourcesOfflineMessage)
            return
        }
        projectSources.removalSent(path)
        onSend(.removeProjectSource(path: path, proof: proof))
    }

    static func sourceRemovedMessage(_ path: String) -> String {
        "Removed " + CardText.plain(path, maxLength: Limits.name) + " from project sources"
    }

    /// The sidebar's and New Session's "Add project source…": Settings opens on Projects
    /// with the add flow ready to type in.
    public func requestAddProjectSource() {
        projectSources.requestAdd()
    }
}
