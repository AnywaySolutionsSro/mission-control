import CoreGraphics
import Foundation

/// The Supervisor page's side columns (LAY1, `SupervisorPageLayout`): the goals or memory
/// column hides and shows with its button or ⌃⌘G, and on a narrow page the feed with ⌃⌘U.
/// A column that goes away while its list or field has the keyboard hands the keyboard to the
/// thread's composer, so the keyboard is never left nowhere.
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

    /// The Goals button, or ⌃⌘G on the page. A wide page hides or shows the column (kept
    /// across launches); a narrower one shows it over the thread, or puts it away.
    @discardableResult public func toggleGoalsColumn() -> Bool {
        guard isShowingSupervisorPage else { return false }
        let page = supervisorPage
        let before = page.columns
        if SupervisorPageLayout.hasGoalsColumn(width: page.width) {
            page.columnsState.goalsCollapsed.toggle()
            page.saveGoalsCollapsed(page.columnsState.goalsCollapsed)
        } else {
            page.columnsState.goalsOverlay.toggle()
        }
        supervisorColumnsChanged(from: before)
        return true
    }

    /// The Suggestions button, or ⌃⌘U on a page too narrow for the feed's column: the feed
    /// shows over the thread, or goes. A wider page always shows it; the key does nothing there.
    @discardableResult public func toggleFeedColumn() -> Bool {
        let page = supervisorPage
        guard isShowingSupervisorPage, !SupervisorPageLayout.hasFeedColumn(width: page.width) else { return false }
        let before = page.columns
        page.columnsState.feedOverlay.toggle()
        supervisorColumnsChanged(from: before)
        return true
    }

    /// The page was chosen again: nothing shows over its thread.
    func resetSupervisorOverlays() {
        supervisorPage.columnsState.goalsOverlay = false
        supervisorPage.columnsState.feedOverlay = false
    }

    /// A side column went away: if it had the keyboard (a list, a goal's title, a note being
    /// edited), the keyboard goes to the thread's composer.
    func supervisorColumnsChanged(from before: SupervisorPageLayout.Columns) {
        let after = supervisorPage.columns
        var handOver = false
        if before.goals.isShown, !after.goals.isShown, goalsColumnHasKeyboard {
            board.hasKeyboard = false
            supervisorPage.memory.hasKeyboard = false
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

    /// The goals or memory column holds the keyboard.
    var goalsColumnHasKeyboard: Bool {
        board.hasKeyboard || boardEditor != nil || supervisorPage.memory.hasKeyboard || supervisorPage.memory.editor != nil
    }
}
