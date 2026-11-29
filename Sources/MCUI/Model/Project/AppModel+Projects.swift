import Foundation
import MCProtocol
import SwiftUI

/// The Studio's explicit projects from the client (P1): adding one (a suggestion, a path,
/// an undo), removing one with an undo, and the suggestions list's keys. Each change is
/// signed on a laptop (`sendProven`); nothing is marked in flight until it is really sent,
/// so a declined Touch ID leaves the list as it was.
extension AppModel {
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
        sources.projectError = nil
        sendProven(.addSource(path: path, kind: .project, depth: 1), reason: Self.addProjectReason) { proof in
            sources.addingProject = path
            return .addProjectSource(path: path, kind: .project, depth: 1, proof: proof)
        }
    }

    /// Takes the project off the list (its folder is untouched). Inside a folder source it
    /// can be undone; outside every one, the first press only asks to confirm.
    public func removeProject(_ status: ProjectSourceStatus) {
        let sources = projectSources
        guard connection == .connected else {
            sources.projectError = Self.sourcesOfflineMessage
            return
        }
        let path = status.source.path
        let undoable = sources.isInsideFolder(status)
        guard undoable || sources.confirmingRemoval == path else {
            sources.confirmingRemoval = path
            return
        }
        sources.confirmingRemoval = nil
        sources.projectError = nil
        sendProven(.removeSource(path: path), reason: Self.removeProjectReason) { proof in
            sources.pendingRemoval = (status.source, undoable)
            return .removeProjectSource(path: path, proof: proof)
        }
    }

    /// Adds the removed project back; while another add is in flight it waits for that one.
    public func undoProjectRemoval() {
        let sources = projectSources
        guard let removed = sources.removed else { return }
        sources.removed = nil
        guard sources.addingProject == nil else {
            sources.queuedAdd = removed.path
            return
        }
        addProject(removed.path)
    }

    /// Sends a queued undo once nothing else is being added.
    func flushQueuedProjectAdd() {
        let sources = projectSources
        guard sources.addingProject == nil, let path = sources.queuedAdd else { return }
        sources.queuedAdd = nil
        addProject(path)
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
