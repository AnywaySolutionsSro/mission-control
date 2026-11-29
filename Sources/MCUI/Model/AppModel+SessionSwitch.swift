import Foundation
import MCProtocol

/// Moving between sessions without going back: the current project's sessions (in the
/// sidebar, the rail and the header's switcher), ⌃⇥ / ⌃⇧⇥ through every session in the
/// sidebar's order, ⌥⌘1…9 to the nth, and ⌘↩ to the next session that needs you.
extension AppModel {
    /// The project on screen: its page, or the project of the shown session.
    public var currentProjectPath: String? {
        if let path = selection.projectPath { return path }
        guard isShowingSession else { return nil }
        return shownSession?.projectPath
    }

    /// The current project's sessions, in the board's order.
    public var currentProjectSessions: [SessionRowModel] {
        guard let path = currentProjectPath else { return [] }
        return sidebarProjects.first { $0.id == path }?.sessions ?? []
    }

    /// The shown session and its siblings, for the header's switcher.
    public var siblingSessions: [SessionRowModel] {
        isShowingSession ? currentProjectSessions : []
    }

    /// Sessions that wait on you (a question, an approval or a trust prompt), project by
    /// project in the sidebar's order.
    public var sessionsNeedingYou: [SessionRowModel] {
        let waiting = Set(sessions.filter { $0.status == .waitingOnMe || $0.trustPrompt != nil }.map(\.id))
        return sidebarProjects.flatMap(\.sessions).filter { waiting.contains($0.id) }
    }

    /// Opens a session in the Sessions area from anywhere: the sidebar, the rail, its
    /// popover or the header's switcher.
    public func switchToSession(_ id: String) {
        openLiveView(sessionId: id)
        select(session: id)
    }

    /// Every session in the sidebar's order: project by project, as listed there.
    var sidebarSessionIds: [String] {
        sidebarProjects.flatMap(\.sessions).map(\.id)
    }

    /// ⌃⇥ / ⌃⇧⇥ (and ⌘] / ⌘[): the next or previous session in the sidebar's order,
    /// wrapping, from any area. With no session shown it opens the first (or last): of the
    /// project whose page is open, else of the sidebar. False when there is nothing to open.
    @discardableResult
    public func stepSession(by offset: Int) -> Bool {
        let shown = isShowingSession ? selection.sessionId : nil
        let onPage = shown == nil ? currentProjectSessions.map(\.id) : []
        guard let id = Self.step(onPage.isEmpty ? sidebarSessionIds : onPage, from: shown, by: offset)
        else { return false }
        switchToSession(id)
        return true
    }

    /// ⌥⌘1…9: the session at `index` (from 0) in the sidebar's order. False when the sidebar
    /// lists fewer.
    @discardableResult
    public func openSession(at index: Int) -> Bool {
        let ids = sidebarSessionIds
        guard ids.indices.contains(index) else { return false }
        switchToSession(ids[index])
        return true
    }

    /// The next session that needs you, in any project, wrapping (⌘↩ with nothing to
    /// decide in the session shown).
    @discardableResult
    public func openNextNeedingYou() -> Bool {
        let shown = isShowingSession ? selection.sessionId : nil
        guard let id = Self.step(sessionsNeedingYou.map(\.id), from: shown, by: 1) else { return false }
        switchToSession(id)
        return true
    }

    /// The switch keys, or nil for any other intent. Modifier shortcuts: they work while a
    /// text input has the keyboard.
    func performSessionSwitch(_ intent: KeyIntent) -> Bool? {
        switch intent {
        case .nextSession: stepSession(by: 1)
        case .previousSession: stepSession(by: -1)
        case .session(let index): openSession(at: index)
        case .jumpToApproval: jumpToApproval()
        default: nil
        }
    }
}
