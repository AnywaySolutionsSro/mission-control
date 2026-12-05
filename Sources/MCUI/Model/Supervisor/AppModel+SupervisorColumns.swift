import CoreGraphics
import Foundation

/// The Supervisor page's side columns (LAY1, `SupervisorPageLayout`): the goals or memory
/// column hides and shows with its button or ⌃⌘G, and on a narrow page the feed with ⌃⌘U.
/// A column that goes while its list or field has the keyboard hands the keyboard to the
/// thread's composer, so the keyboard is never left nowhere; a goal's or note's text being
/// typed there is kept (or dropped when there is nothing to keep) and shows again with it.
extension AppModel {
    /// The page laid itself out `width` wide. Crossing a width where a side column appears or
    /// goes drops that column's "shown over the thread": it is now a column, or hidden.
    public func supervisorPageResized(to width: CGFloat) {
        let page = supervisorPage
        guard page.width != width else { return }
        let before = page.columns
        let old = page.width
        page.width = width
        if SupervisorPageLayout.hasGoalsColumn(width: old) != SupervisorPageLayout.hasGoalsColumn(width: width) {
            page.columnsState.goalsOverlay = false
        }
        if SupervisorPageLayout.hasFeedColumn(width: old) != SupervisorPageLayout.hasFeedColumn(width: width) {
            page.columnsState.feedOverlay = false
        }
        supervisorColumnsChanged(from: before)
    }

    /// The goals key and button do something: on the page.
    public var canToggleGoalsColumn: Bool { isShowingSupervisorPage }

    /// The feed's key and button do something: on the page, when it is too narrow for the
    /// feed's column.
    public var canToggleFeedColumn: Bool {
        isShowingSupervisorPage && !SupervisorPageLayout.hasFeedColumn(width: supervisorPage.width)
    }

    /// The Goals button, or ⌃⌘G on the page. A wide page hides or shows the column (kept
    /// across launches); a narrower one shows it over the thread, or puts it away.
    @discardableResult public func toggleGoalsColumn() -> Bool {
        guard canToggleGoalsColumn else { return false }
        let page = supervisorPage
        let before = page.columns
        if SupervisorPageLayout.hasGoalsColumn(width: page.width) {
            setGoalsCollapsed(!page.columnsState.goalsCollapsed)
        } else {
            setOverlay(.goals, shown: !page.columnsState.goalsOverlay)
        }
        supervisorColumnsChanged(from: before)
        return true
    }

    /// The Suggestions button, or ⌃⌘U on a page too narrow for the feed's column: the feed
    /// shows over the thread, or goes. A wider page always shows it; the key does nothing there.
    @discardableResult public func toggleFeedColumn() -> Bool {
        guard canToggleFeedColumn else { return false }
        let before = supervisorPage.columns
        setOverlay(.feed, shown: !supervisorPage.columnsState.feedOverlay)
        supervisorColumnsChanged(from: before)
        return true
    }

    /// A ⌘K row is about to give the goals or memory column the keyboard: the column shows
    /// first. A wide page un-hides it; a narrower one shows it over the thread. Before the
    /// page was ever laid out (width 0) both are done, so it shows whatever the width.
    func revealGoalsColumn() {
        let width = supervisorPage.width
        let wide = SupervisorPageLayout.hasGoalsColumn(width: width)
        if wide || width == 0, supervisorPage.columnsState.goalsCollapsed {
            setGoalsCollapsed(false)
        }
        if !wide { setOverlay(.goals, shown: true) }
    }

    /// The feed is about to get the keyboard: on a page too narrow for its column it shows
    /// over the thread.
    func revealFeedColumn() {
        if !SupervisorPageLayout.hasFeedColumn(width: supervisorPage.width) {
            setOverlay(.feed, shown: true)
        }
    }

    /// Escape with nothing else to close (or in the composer, first): the overlay shown last
    /// goes. True when one went.
    @discardableResult func closeLastSupervisorOverlay() -> Bool {
        guard isShowingSupervisorPage else { return false }
        let before = supervisorPage.columns
        let goals = before.goals == .overlay
        let feed = before.feed == .overlay
        guard goals || feed else { return false }
        let closesGoals = goals && (!feed || supervisorPage.columnsState.lastOpened != .feed)
        setOverlay(closesGoals ? .goals : .feed, shown: false)
        supervisorColumnsChanged(from: before)
        return true
    }

    /// A click on the thread or its composer: every overlay goes.
    public func closeSupervisorOverlays() {
        let before = supervisorPage.columns
        guard before.goals == .overlay || before.feed == .overlay else { return }
        resetSupervisorOverlays()
        supervisorColumnsChanged(from: before)
    }

    /// The page was chosen again: nothing shows over its thread.
    func resetSupervisorOverlays() {
        setOverlay(.goals, shown: false)
        setOverlay(.feed, shown: false)
    }

    private func setGoalsCollapsed(_ collapsed: Bool) {
        supervisorPage.columnsState.goalsCollapsed = collapsed
        supervisorPage.saveGoalsCollapsed(collapsed)
    }

    private func setOverlay(_ side: SupervisorColumnsState.Side, shown: Bool) {
        switch side {
        case .goals: supervisorPage.columnsState.goalsOverlay = shown
        case .feed: supervisorPage.columnsState.feedOverlay = shown
        }
        if shown { supervisorPage.columnsState.lastOpened = side }
    }

    /// A side column went away: if it had the keyboard (a list, a goal's title, a note being
    /// edited), the keyboard goes to the thread's composer.
    func supervisorColumnsChanged(from before: SupervisorPageLayout.Columns) {
        let after = supervisorPage.columns
        if !before.goals.isShown, after.goals.isShown {
            // A kept title or note shows again with its field, which takes the keyboard.
            supervisorPage.editorsKeptHidden = false
        }
        var handOver = false
        if before.goals.isShown, !after.goals.isShown, goalsColumnHasKeyboard {
            board.hasKeyboard = false
            supervisorPage.memory.hasKeyboard = false
            dropUntypedEditors()
            supervisorPage.editorsKeptHidden = boardEditor != nil || supervisorPage.memory.editor != nil
            handOver = true
        }
        if before.feed.isShown, !after.feed.isShown, suggestions.hasKeyboard {
            suggestions.keyboardChanged(false)
            handOver = true
        }
        if handOver {
            supervisorPanel.isFocused = true
        }
    }

    /// A goal's title with nothing typed, or a note's text emptied or left as it was, holds
    /// nothing to lose: it is put away. Anything typed stays and shows again with the column.
    private func dropUntypedEditors() {
        if let editor = boardEditor, editor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            boardEditor = nil
        }
        let memory = supervisorPage.memory
        if let editor = memory.editor,
            editor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || editor.text == memory.notes.first(where: { $0.id == editor.noteId })?.text
        {
            memory.editor = nil
        }
    }

    /// The goals or memory column holds the keyboard: its list, or a field being typed in
    /// (not one only kept while the column was hidden).
    var goalsColumnHasKeyboard: Bool {
        let editing = !supervisorPage.editorsKeptHidden && (boardEditor != nil || supervisorPage.memory.editor != nil)
        return board.hasKeyboard || supervisorPage.memory.hasKeyboard || editing
    }
}
