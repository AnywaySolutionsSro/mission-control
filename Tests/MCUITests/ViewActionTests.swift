import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Button actions and view helpers, called directly.
@MainActor
struct ViewActionTests {
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let sent = sent
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        return model
    }

    @Test func cardButtons() {
        let model = makeModel()
        let second = model.cards[1]
        let card = DecisionCard(model: model, card: second, isSelected: false, isReplying: false, canDecide: true)
        card.select()
        #expect(model.selection.decisionId == second.id)
        card.reply()
        #expect(model.isReplying)
        card.openLiveView()
        #expect(model.selection == InboxSelection(area: .sessions, decisionId: second.id, sessionId: "s-21c9"))
        card.approve()
        let first = model.cards[0]
        DecisionCard(model: model, card: first, isSelected: true, isReplying: false, canDecide: true).deny()
        #expect(sent.all == [
            .watchTimeline(sessionId: "s-21c9", after: nil),
            .decide(id: second.id, verdict: .allow, message: nil),
            .decide(id: first.id, verdict: .deny, message: nil),
        ])
    }

    @Test func openFullCommandOpensTheWellAndSelectsTheCard() {
        let model = makeModel()
        let long = Fixtures.decision(7, session: "s-7f3a", headline: "h", detail: String(repeating: "z", count: 700), age: 1)
        model.apply(.event(seq: 40, .decisionCreated(long)))
        let card = model.cards.first { $0.id == long.id }!
        let view = DecisionCard(model: model, card: card, isSelected: false, isReplying: false, canDecide: true)
        view.approve()
        #expect(sent.all.isEmpty)
        view.openFullCommand()
        #expect(model.selection.decisionId == long.id)
        #expect(model.isShowingFullDetail(long.id))
        view.approve()
        #expect(sent.all == [.decide(id: long.id, verdict: .allow, message: nil)])
    }

    @Test func menuBarRowButtons() {
        let model = makeModel()
        let cards = model.cards
        MenuBarRow(model: model, card: cards[0], onOpen: {}).approve()
        MenuBarRow(model: model, card: cards[1], onOpen: {}).deny()
        #expect(sent.all == [
            .decide(id: cards[0].id, verdict: .allow, message: nil),
            .decide(id: cards[1].id, verdict: .deny, message: nil),
        ])
    }

    @Test func rowsTilesAndSidebar() {
        let model = makeModel()
        let row = model.sessionRows[3]
        SessionRow(model: model, row: row, isSelected: false).select()
        #expect(model.selection.sessionId == row.id)
        SessionTile(model: model, row: model.sessionRows[0]).open()
        #expect(model.selection.sessionId == model.sessionRows[0].id)
        SidebarItem(model: model, area: .decided, count: 0, isSelected: false, isExpanded: false).select()
        #expect(model.selection.area == .decided)
        ProjectChoice(model: model, project: model.projectChoices[0], isSelected: false).choose()
        #expect(model.newSessionProjectPath == model.projectChoices[0].id)
        #expect(model.newSessionStep == .permissions)
    }

    @Test func focusHelpersAreSafeOutsideAWindow() {
        let model = makeModel()
        SearchField(model: model).focus()
        ReplyField(model: model, agent: .claude).focus()
        RootView(model: model, terminalHost: nil).focusKeyboard()
        RootView(model: model, terminalHost: nil).composerChanged()
        model.beginNewSession()
        RootView(model: model, terminalHost: nil).composerChanged()
    }

    /// Outside a window no field is focused, so each reports "not editing".
    @Test func textFieldsReportFocus() {
        let model = makeModel()
        for input in [TextInput.search, .reply, .newSessionPrompt] {
            model.setEditing(input, true)
        }
        SearchField(model: model).reportFocus()
        ReplyField(model: model, agent: .claude).reportFocus()
        model.promptFocusChanged(false)
        #expect(!model.isEditingText)
        for input in [TextInput.search, .reply, .newSessionPrompt] {
            model.setEditing(input, true)
        }
        SearchField(model: model).endEditing()
        ReplyField(model: model, agent: .claude).endEditing()
        NewSessionSheet(model: model).endEditing()
        #expect(!model.isEditingText)
    }

    @Test func anUndoToastShowsItsButton() {
        let model = makeModel()
        var undone = false
        model.showUndoToast("Idea dismissed", commit: {}, undo: { undone = true })
        let host = NSHostingView(rootView: ToastView(model: model))
        host.frame = CGRect(x: 0, y: 0, width: 480, height: 80)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0)
        // Typing in a field: the button stays, without its ⌘Z.
        model.setEditing(.search, true)
        let typing = NSHostingView(rootView: ToastView(model: model))
        typing.frame = CGRect(x: 0, y: 0, width: 480, height: 80)
        typing.layoutSubtreeIfNeeded()
        #expect(typing.fittingSize.width > 0)
        model.undoToast()
        #expect(undone)
    }

    @Test func theReplyPlaceholderNamesTheSessionsAgent() {
        #expect(ReplyField.placeholder(for: .claude) == "Tell Claude what to do instead")
        #expect(ReplyField.placeholder(for: .codex) == "Tell Codex what to do instead")
        #expect(ReplyField.placeholder(for: .unknown) == "Tell the agent what to do instead")
        let model = makeModel()
        #expect(model.agent(ofSession: "s-none") == .unknown)
        #expect(model.agent(ofSession: Fixtures.sessions[0].id) == Fixtures.sessions[0].agent)
    }

    @Test func terminalErrorMessages() {
        #expect(TerminalPane.message(for: .unsafeSessionName).contains("not safe"))
        #expect(TerminalPane.message(for: .tmuxNotFound).contains("brew install tmux"))
    }

    @Test func rootHandlesKeyEvents() {
        let model = makeModel()
        let root = RootView(model: model, terminalHost: nil)
        #expect(root.handle(FakeKeyPress(key: "j", modifiers: [])) == .handled)
        #expect(root.handle(FakeKeyPress(key: "z", modifiers: [])) == .ignored)
        #expect(root.hostLabel == "This Mac")
        #expect(RootView(model: model, terminalHost: HostAddress("studio")).hostLabel == "studio")
    }

    @Test func pillStyleHelpers() {
        #expect(PillStyle.pressedOpacity(true) < PillStyle.pressedOpacity(false))
        #expect(PillStyle.enabledOpacity(false) < PillStyle.enabledOpacity(true))
    }

    /// Approve is green, deny a red tint, primary blue; bare kinds draw no fill.
    @Test func pillKindsCarryTheirMeaning() {
        #expect(PillStyle.fill(.primary) == Palette.primaryFill)
        #expect(PillStyle.fill(.approve) == Palette.approveFill)
        #expect(PillStyle.fill(.deny) == Palette.dangerSoft)
        #expect(PillStyle.fill(.outline) == .clear)
        #expect(PillStyle.fill(.quiet) == .clear)
        #expect(PillStyle.foreground(.primary) == Palette.primaryText)
        #expect(PillStyle.foreground(.approve) == Palette.primaryText)
        #expect(PillStyle.foreground(.deny) == Palette.danger)
        #expect(PillStyle.foreground(.outline) == Palette.textPrimary)
        #expect(PillStyle.foreground(.quiet) == Palette.textSecondary)
        #expect(PillStyle.border(.deny) == Palette.danger.opacity(0.35))
        #expect(PillStyle.border(.outline) == Palette.strokeStrong)
        for kind in [PillStyle.Kind.primary, .approve, .quiet] {
            #expect(PillStyle.border(kind) == .clear)
        }
    }

    @Test func statusChipStyles() {
        #expect(StatusChip.style(for: .waitingOnMe).tone == .signal)
        #expect(StatusChip.style(for: .working) == (label: "working", tone: .accent, symbol: "waveform"))
        #expect(StatusChip.style(for: .idle) == (label: "idle", tone: .neutral, symbol: nil))
        #expect(StatusChip.style(for: .done) == (label: "done", tone: .success, symbol: "checkmark"))
        #expect(StatusChip.style(for: .errored).tone == .danger)
        #expect(StatusChip.style(for: .unknown) == (label: "unknown", tone: .neutral, symbol: nil))
    }

    /// Every tone has its own solid and soft colour from the one semantic family.
    @Test func chipTonesMapToTheFamily() {
        let expected: [ChipTone: (Color, Color)] = [
            .signal: (Palette.warning, Palette.signalSoft),
            .accent: (Palette.accent, Palette.accentSoft),
            .success: (Palette.success, Palette.successSoft),
            .danger: (Palette.danger, Palette.dangerSoft),
            .neutral: (Palette.textSecondary, Palette.neutralSoft),
            .violet: (Palette.violet, Palette.violetSoft),
            .teal: (Palette.teal, Palette.tealSoft),
        ]
        for tone in ChipTone.allCases {
            #expect(tone.foreground == expected[tone]?.0)
            #expect(tone.background == expected[tone]?.1)
        }
    }

    @Test func toastTones() {
        #expect(ToastView.tone(.conflict) == .accent)
        #expect(ToastView.tone(.error) == .danger)
        #expect(ToastView.tone(.info) == .accent)
    }

    @Test func searchFocusRing() {
        #expect(Interaction.focusRing(isFocused: true, rest: .clear) == Palette.accent.opacity(0.7))
        #expect(Interaction.focusRing(isFocused: false, rest: .clear) == .clear)
    }

    /// Connected is green, reconnecting amber, failed red, each with a soft tint.
    @Test func connectionTones() {
        #expect(ConnectionDescription.Tone.good.color == Palette.success)
        #expect(ConnectionDescription.Tone.pending.color == Palette.signal)
        #expect(ConnectionDescription.Tone.bad.color == Palette.danger)
        #expect(ConnectionDescription.Tone.good.soft == Palette.successSoft)
        #expect(ConnectionDescription.Tone.pending.soft == Palette.warningSoft)
        #expect(ConnectionDescription.Tone.bad.soft == Palette.dangerSoft)
    }

    @Test func connectionDescriptions() {
        #expect(ConnectionDescription.describe(.connecting).tone == .pending)
        #expect(ConnectionDescription.describe(.connected).status == "connected")
        #expect(ConnectionDescription.describe(.reconnecting(attempt: 2)).status == "reconnecting · attempt 2")
        let failed = ConnectionDescription.describe(.failed("\u{1B}[31mboom\u{202E}"))
        #expect(failed.status == "failed · boom")
        #expect(failed.tone == .bad)
    }

    @Test func decidedOutcomes() {
        #expect(DecidedRow.outcome(.allowed).label == "allowed")
        #expect(DecidedRow.outcome(.allowed).tone == .success)
        #expect(DecidedRow.outcome(.denied).tone == .danger)
        #expect(DecidedRow.outcome(.expired).symbol == "clock")
        #expect(DecidedRow.outcome(.pending).symbol == "hourglass")
    }

    @Test func decidedByLabels() {
        let model = makeModel()
        let record = Fixtures.decision(50, session: "s-7f3a", headline: "h", detail: "d", age: 1)
        let expired = DecisionRecord(
            id: record.id, sessionId: record.sessionId, requestId: record.requestId, toolName: "Bash",
            headline: "h", detail: "d", status: .expired, decidedBy: nil, reason: nil,
            createdAt: record.createdAt, decidedAt: nil
        )
        model.apply(.event(seq: 99, .decisionResolved(expired)))
        #expect(model.decidedRows.first?.decidedBy == "host")
        #expect(model.decidedRows.first?.decidedAt == record.createdAt)
    }

    @Test func subtitles() {
        #expect(SessionsBoard.subtitle(total: 1, waiting: 0) == "1 session")
        #expect(SessionsBoard.subtitle(total: 4, waiting: 2) == "4 sessions · 2 waiting on you")
    }

    @Test func toastSymbols() {
        #expect(ToastView.symbol(.conflict) != ToastView.symbol(.error))
        #expect(ToastView.symbol(.info) == "checkmark.circle")
    }

    @Test(arguments: [
        (0.0, "now"), (4, "now"), (48, "48s"), (720, "12m"), (7_200, "2h"), (172_800, "2d"),
    ])
    func ages(seconds: Double, expected: String) {
        #expect(Age.format(from: Fixtures.ago(seconds), to: Fixtures.now) == expected)
    }

    @Test func paletteResolvesBothAppearances() {
        #expect(Palette.isDark(NSAppearance(named: .darkAqua)!))
        #expect(!Palette.isDark(NSAppearance(named: .aqua)!))
    }

    @Test func areaTitlesAndSymbols() {
        #expect(AppArea.allCases.map(\.title) == ["Home", "Inbox", "Sessions", "Decided for you", "Supervisor", "Dashboard"])
        #expect(Set(AppArea.allCases.map(\.symbol)).count == 6)
        #expect(AppArea.home.id == 0)
        #expect(AppArea.sessions.id == 2)
    }

    @Test func sessionsWithEqualActivitySortById() {
        let model = AppModel(now: Fixtures.now)
        let a = Fixtures.session("s-b", project: "p", status: .idle, age: 10, task: nil)
        let b = Fixtures.session("s-a", project: "p", status: .idle, age: 10, task: nil)
        model.apply(.snapshot(sessions: [a, b], pending: []))
        #expect(model.sessions.map(\.id) == ["s-a", "s-b"])
    }
}
