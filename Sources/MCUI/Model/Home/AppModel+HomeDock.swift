import Foundation
import MCProtocol

/// Home docks the supervisor panel on its right: the same global thread as the ⌘J panel,
/// about Home. While docked the thread is subscribed even with the ⌘J panel closed, and the
/// ⌘J panel is not drawn on Home (no second copy). In a narrow window Home shows the usual
/// edge tab and panel instead (`dockFits`).
extension AppModel {
    /// The docked panel is on screen: Home shows, and its window is wide enough; or the
    /// Supervisor page shows, whose thread column it is at every width.
    public var isSupervisorDocked: Bool {
        (isShowingHome && supervisorPanel.dockFits) || isShowingSupervisorPage
    }

    /// The thread is wanted: the ⌘J panel is open, or the docked one shows.
    var wantsSupervisorThread: Bool {
        supervisorPanel.isOpen || isSupervisorDocked
    }

    /// Home reports whether its window fits the docked panel.
    public func setHomeDockFits(_ fits: Bool) {
        guard supervisorPanel.dockFits != fits else { return }
        supervisorPanel.dockFits = fits
        supervisorDockChanged()
    }

    /// Something that docks or undocks the panel changed (the area, a project page, the
    /// window's width): subscribe or unsubscribe, and drop the keyboard of a panel that went away.
    func supervisorDockChanged() {
        if !wantsSupervisorThread, supervisorPanel.isFocused {
            supervisorPanel.isFocused = false
            blurToken += 1
        }
        syncSupervisorSubscription()
    }

    /// Asks the host for the thread when it becomes wanted and closes it when it no longer is,
    /// each once; while offline only the wish is noted (`resubscribeSupervisorPanel` sends it).
    func syncSupervisorSubscription() {
        let wanted = wantsSupervisorThread
        guard wanted != supervisorPanel.isSubscribed else { return }
        supervisorPanel.isSubscribed = wanted
        if connection == .connected {
            onSend(wanted ? .openSupervisor : .closeSupervisor)
        }
    }

    /// ⌘J on Home: the docked composer takes the keyboard, or gives it back to the window.
    func toggleDockedSupervisorFocus() {
        if supervisorPanel.isFocused {
            leaveDockedSupervisor()
        } else {
            supervisorPanel.isFocused = true
        }
    }

    /// Escape in the docked composer: the panel stays, the window takes the keyboard back.
    public func leaveDockedSupervisor() {
        supervisorPanel.askedFrom = nil
        guard supervisorPanel.isFocused else { return }
        supervisorPanel.isFocused = false
        blurToken += 1
    }
}
