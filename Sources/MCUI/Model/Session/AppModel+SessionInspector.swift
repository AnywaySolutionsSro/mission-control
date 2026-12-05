import Foundation

/// The open session's inspector (SES1, `SessionInspectorLayout`): its button or ⌃⌘I hides or
/// shows it. On a wide session it is a column and the choice is kept across launches; on a
/// narrow one it shows over the conversation until it is put away, the session changes or the
/// session widens. Neither way moves the keyboard: the inspector's controls never take it.
extension AppModel {
    /// The session view laid itself out in `widthClass`. Crossing the inspector's column width
    /// drops "shown over the conversation": it is now a column, or hidden.
    public func sessionResized(to widthClass: SessionWidthClass) {
        let store = sessionInspector
        guard store.widthClass != widthClass else { return }
        if store.widthClass?.isWide != widthClass.isWide {
            store.state.isOverlaid = false
        }
        store.widthClass = widthClass
    }

    /// The inspector's key and button do something: a session is shown on the Sessions page.
    public var canToggleInspector: Bool {
        selection.area == .sessions && shownSession != nil
    }

    /// The header's inspector button, or ⌃⌘I. A wide session hides or shows the column (kept
    /// across launches); a narrow one shows it over the conversation, or puts it away.
    @discardableResult public func toggleInspector() -> Bool {
        guard canToggleInspector else { return false }
        let store = sessionInspector
        if store.widthClass?.isWide == true {
            store.state.isShown.toggle()
            store.saveShown(store.state.isShown)
        } else {
            store.state.isOverlaid.toggle()
        }
        return true
    }

    /// Another session shows, or the overlay's close button: nothing stays over the
    /// conversation.
    public func closeInspectorOverlay() {
        if sessionInspector.state.isOverlaid {
            sessionInspector.state.isOverlaid = false
        }
    }

    /// The notices of `sessionId` that show: its banners less those put away.
    func notices(for sessionId: String) -> [SessionBanner] {
        let dismissed = sessionInspector.dismissed(in: sessionId)
        return banners(for: sessionId).filter { !dismissed.contains($0) }
    }

    /// A notice's ×: it goes until it changes or clears (`pruneDismissedNotices`). Only a
    /// notice that shows can be put away, and a session keeps at most one of each kind.
    func dismissNotice(_ notice: SessionBanner, sessionId: String) {
        guard banners(for: sessionId).contains(notice) else { return }
        let kept = sessionInspector.dismissed(in: sessionId).filter { $0.id != notice.id }
        sessionInspector.dismissedNotices[sessionId] = kept + [notice]
    }

    /// After each message from the host: a put-away notice whose problem has cleared (its
    /// banner no longer shows, or its session is gone) is forgotten, so the same problem
    /// coming back shows again. Sessions with nothing put away cost nothing.
    func pruneDismissedNotices() {
        let dismissed = sessionInspector.dismissedNotices
        guard !dismissed.isEmpty else { return }
        var kept: [String: [SessionBanner]] = [:]
        for (sessionId, notices) in dismissed {
            let current = banners(for: sessionId)
            let still = notices.filter { current.contains($0) }
            if !still.isEmpty { kept[sessionId] = still }
        }
        if kept != dismissed {
            sessionInspector.dismissedNotices = kept
        }
    }
}
