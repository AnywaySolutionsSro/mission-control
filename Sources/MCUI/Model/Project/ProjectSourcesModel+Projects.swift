import Foundation
import MCProtocol

/// The explicit projects and the suggestions (P1), derived from each sources list the
/// Studio sends, and the keyboard's place among the suggestions.
extension ProjectSourcesModel {
    /// Splits `list` into projects and folders and gathers the suggestions; the highlight
    /// keeps its place (on the row that took the added one's).
    func derive(_ list: [ProjectSourceStatus]) {
        explicitProjects = list.filter { $0.source.kind == .project }
        folderSources = list.filter { $0.source.kind != .project }
        var seen = Set<String>()
        projectSuggestions = folderSources.flatMap(\.suggestions)
            .filter { seen.insert($0.path).inserted }
            .sorted { ($0.name, $0.path) < ($1.name, $1.path) }
        addingProject = nil
        confirmRemoval()
        highlight(highlightedSuggestion)
    }

    /// Once the list no longer holds the project being removed, its undo is offered.
    private func confirmRemoval() {
        guard let pending = pendingRemoval, !explicitProjects.contains(where: { $0.source == pending.source }) else {
            return
        }
        pendingRemoval = nil
        if pending.undoable { removed = pending.source }
    }

    /// Whether `status` lies inside a folder source, so it can be added back from here.
    func isInsideFolder(_ status: ProjectSourceStatus) -> Bool {
        folderSources.contains { status.source.path.hasPrefix($0.source.path + "/") }
    }

    public func cancelRemoval() {
        confirmingRemoval = nil
    }

    /// Puts the keyboard on suggestion `index`, kept inside the list.
    func highlight(_ index: Int) {
        highlightedSuggestion = max(0, min(index, projectSuggestions.count - 1))
    }

    /// The suggestion the keyboard is on, if any.
    var highlightedProject: ProjectInfo? {
        projectSuggestions.indices.contains(highlightedSuggestion) ? projectSuggestions[highlightedSuggestion] : nil
    }

    public func dismissUndo() {
        removed = nil
    }

    /// The last part of a project's path: its name.
    static func name(of status: ProjectSourceStatus) -> String {
        (status.source.path as NSString).lastPathComponent
    }
}
