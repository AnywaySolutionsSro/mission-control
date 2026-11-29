import Foundation
import MCProtocol
import SwiftUI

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

    /// The sidebar's and New Session's "Add project…": Settings opens on Projects
    /// with the add flow ready to type in.
    public func requestAddProjectSource() {
        projectSources.requestAdd()
    }

    // MARK: Projects (P1)

    static let addProjectReason = "add a project on the Studio"
    static let removeProjectReason = "remove a project from the Studio’s list"
    /// What each connection asks for: the agents (New session, Settings → Agents), the
    /// projects (the sidebar lists them, each with its logo) and the sources (the
    /// sidebar's suggestion count).
    static let connectRequests: [ClientMessage] = [.listAgents, .listProjects, .listProjectSources]

    /// Adds the folder at `path` (a suggestion's, or one removed a moment ago) as a project.
    public func addProject(_ path: String) {
        let sources = projectSources
        guard connection == .connected else {
            sources.projectError = Self.sourcesOfflineMessage
            return
        }
        guard sources.addingProject == nil else { return }
        sources.addingProject = path
        sources.projectError = nil
        sendProven(.addSource(path: path, kind: .project, depth: 1), reason: Self.addProjectReason) { proof in
            .addProjectSource(path: path, kind: .project, depth: 1, proof: proof)
        }
    }

    /// Takes the project off the list (its folder is untouched) and offers to undo that.
    public func removeProject(_ status: ProjectSourceStatus) {
        guard connection == .connected else {
            projectSources.projectError = Self.sourcesOfflineMessage
            return
        }
        let path = status.source.path
        projectSources.removed = status.source
        sendProven(.removeSource(path: path), reason: Self.removeProjectReason) { proof in
            .removeProjectSource(path: path, proof: proof)
        }
    }

    public func undoProjectRemoval() {
        guard let removed = projectSources.removed else { return }
        projectSources.removed = nil
        addProject(removed.path)
    }

    /// The suggestions list's keys: ↓/j and ↑/k move, Return or `a` adds the one the keyboard
    /// is on. True when the key was taken.
    func handleSuggestionKey(_ input: KeyInput) -> Bool {
        guard input.modifiers.isEmpty else { return false }
        let sources = projectSources
        switch input.key {
        case KeyEquivalent.downArrow.character, "j":
            sources.highlight(sources.highlightedSuggestion + 1)
        case KeyEquivalent.upArrow.character, "k":
            sources.highlight(sources.highlightedSuggestion - 1)
        case KeyEquivalent.return.character, "a":
            if let project = sources.highlightedProject { addProject(project.path) }
        default:
            return false
        }
        return true
    }

    /// The sidebar's "N suggestions": Settings opens on Projects with the suggestions focused.
    public func requestProjectSuggestions() {
        projectSources.requestSuggestions()
    }
}
