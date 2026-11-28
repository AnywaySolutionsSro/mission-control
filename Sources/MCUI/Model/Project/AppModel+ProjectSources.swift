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

    public func removeProjectSource(_ path: String) {
        guard connection == .connected else {
            projectSources.submitFailed(Self.sourcesOfflineMessage)
            return
        }
        sendProven(.removeSource(path: path), reason: Self.removeSourceReason) { proof in
            .removeProjectSource(path: path, proof: proof)
        }
    }

    /// The sidebar's and New Session's "Add project source…": Settings opens on Projects
    /// with the add flow ready to type in.
    public func requestAddProjectSource() {
        projectSources.requestAdd()
    }
}
