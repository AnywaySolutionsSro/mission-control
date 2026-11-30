import Foundation
import MCProtocol

/// The Supervisor page (⌘4, spec §8.1): goals or memory, the global thread docked beside them
/// and the feed. Entering it puts the keyboard in the thread's composer; nothing on it takes
/// the keyboard by itself afterwards. Asking from anywhere (⌘K, type, ⌥↩, spec §8.2) sends the
/// typed text with what is on screen, and Escape in the composer gives the keyboard back to
/// where it was before the palette opened.
extension AppModel {
    /// The Supervisor page is on screen (no project page over it).
    public var isShowingSupervisorPage: Bool {
        selection.area == .supervisor && !isShowingProject
    }

    /// The page was chosen (⌘4, the sidebar, the menu): its composer takes the keyboard.
    func supervisorPageShown() {
        resetSupervisorOverlays()
        supervisorPanel.askedFrom = nil
        supervisorPanel.isFocused = true
    }

    /// Shows the page on `tab`, without moving the keyboard into the composer.
    func showSupervisorPage(tab: SupervisorPageTab) {
        selection.area = .supervisor
        selection.projectPath = nil
        supervisorPage.tab = tab
    }

    /// The tab picker on the page.
    public func chooseSupervisorTab(_ tab: SupervisorPageTab) {
        supervisorPage.tab = tab
    }

    // MARK: Asking from anywhere

    /// ⌥↩ in the palette, or its "Ask the Supervisor" row: the typed text goes to the global
    /// thread with what is under the palette as context. The palette closes without taking
    /// the keyboard back: the composer gets it, and Escape there returns it.
    func askSupervisorFromPalette() {
        guard let state = palette else { return }
        let text = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let context = supervisorContext(for: supervisorTarget)
        palette = nil
        editingFields.remove(.palette)
        lowerBackdrop()
        askSupervisor(text, context: context, returnTo: state.returnTo)
    }

    /// Sends `text` to the global thread about `context` and shows the thread with the keyboard
    /// in its composer (docked on Home and on the Supervisor page, else the ⌘J panel). When it
    /// cannot go now (no link, the budget, an answer pending) it waits in the composer instead.
    func askSupervisor(_ text: String, context: SupervisorContext, returnTo: FocusReturn) {
        supervisorPanel.isDoctor = false
        if !isSupervisorDocked {
            openSupervisorPanel()
        }
        let message = ClientMessage.sendSupervisorMessage(text: text, context: context)
        if canSendSupervisorMessage, message.isServed(by: hostFeatures), text.utf8.count <= Self.supervisorMessageLimit {
            supervisorPanel.isAwaitingReply = true
            onSend(message)
        } else {
            // Kept for later, after whatever was already being typed.
            let draft = supervisorPanel.draft
            supervisorPanel.draft = draft.isEmpty ? text : draft + "\n" + text
        }
        // Asked from this same composer: Escape there only leaves it.
        supervisorPanel.askedFrom = returnTo == .supervisorComposer ? nil : returnTo
        supervisorPanel.isFocused = true
    }

    /// Escape in the thread's composer: the ⌘J panel closes (docked, it stays), and the
    /// keyboard goes back to where a question from the palette took it from, if it did.
    public func cancelSupervisorComposer(isDocked: Bool) {
        let back = supervisorPanel.askedFrom
        if isDocked {
            leaveDockedSupervisor()
        } else {
            closeSupervisorPanel()
        }
        if let back { returnFocus(back) }
    }

    // MARK: The palette's rows

    /// Does what a row of the palette's Supervisor section says.
    func performSupervisorRow(_ row: SupervisorPaletteRows.Row) {
        switch row {
        case .whatNeedsMe:
            askSupervisor(SupervisorPaletteRows.whatNeedsMePrompt, context: supervisorContext(for: supervisorTarget), returnTo: .none)
        case .nextStep:
            showSupervisorPage(tab: .goals)
            supervisorPage.wantsNextStep = true
            boardArrivedForPage()
        case .goals:
            showSupervisorPage(tab: .goals)
            revealGoalsColumn()
            takeBoard()
        case .newGoal:
            showSupervisorPage(tab: .goals)
            revealGoalsColumn()
            beginNewGoal()
        case .memory:
            showSupervisorPage(tab: .memory)
            revealGoalsColumn()
            takeMemory()
        case .briefing:
            showBriefing()
        case .doctor:
            // On, whatever it was: the panel shows with the keyboard in its editor.
            setSupervisorDoctor(false)
            toggleSupervisorDoctor()
        case .revokeGrants:
            // As ⌃⌘.: no further question, every grant ends.
            _ = revokeAllGrants()
        }
    }

    /// The board arrived or changed: a waiting "Start the next step" selects the first next
    /// step among the open goals and opens it (its brief, or a request for one).
    func boardArrivedForPage() {
        guard supervisorPage.wantsNextStep, board.hasLoaded else { return }
        supervisorPage.wantsNextStep = false
        let open = board.shownGoals.filter { GoalBoardStore.isOpen($0.goal) }
        guard let step = open.lazy.compactMap({ BoardProgress.next(in: $0.steps) }).first else {
            return showToast(.info, Self.noNextStepMessage)
        }
        startStep(step.id)
    }

    /// The palette's first row on the Supervisor page (the first followed goal's next step) or
    /// a project page (that project's goals, followed first): ⌘K, Return opens it. Nil when the
    /// board is not on screen or has no such step.
    func nextStepRow() -> PaletteRow? {
        guard hostServesAssistant, board.hasLoaded, isShowingSupervisorPage || projectPage != nil else { return nil }
        let open = board.shownGoals.filter { GoalBoardStore.isOpen($0.goal) }
        let goals = isShowingSupervisorPage ? open.filter(\.goal.follows) : open.filter(\.goal.follows) + open.filter { !$0.goal.follows }
        guard let step = goals.lazy.compactMap({ BoardProgress.next(in: $0.steps) }).first else { return nil }
        return SupervisorPaletteRows.nextStepRow(step)
    }

    /// The board's Return on step `id`, if the board still shows it (its goal unfolded first).
    func startStep(_ id: UUID) {
        guard let plan = board.shownGoals.first(where: { $0.steps.contains { $0.id == id } }) else { return }
        board.setCollapsed(plan.id, false)
        board.select(id)
        openSelectedStep()
    }

    static let noNextStepMessage = "No goal has a step ready to start."
    static let noBriefingMessage = "There is no briefing in the feed yet."

    /// "Today's briefing": the page, with the newest briefing selected in its feed.
    func showBriefing() {
        showSupervisorPage(tab: supervisorPage.tab)
        guard let row = suggestions.rows.first(where: { $0.kind == .briefing }) else {
            return showToast(.info, Self.noBriefingMessage)
        }
        suggestions.select(row.id)
        revealFeedColumn()
        suggestions.takeKeyboard()
    }
}
