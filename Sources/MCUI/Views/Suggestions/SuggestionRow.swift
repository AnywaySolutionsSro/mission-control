import MCProtocol
import SwiftUI

/// One suggestion: its whole title, its kind, its detail (four lines, all of it while the row
/// is selected), its button, and a menu with Snooze, Dismiss and "Don't suggest this again".
/// The button sits on the title's line when the row is wide, under the text when it is not
/// (`SuggestionHeadLayout`). An update first shows the exact command and what
/// runs with it; only its second click (or Return) sends it. Its log then streams below in a
/// box of fixed height, and the row ends with a result chip.
///
/// A two-finger swipe right does what the button does (`act`), and a swipe left dismisses
/// the row with Undo (`AppModel.swipeDismissSuggestion`); the row follows the fingers over a
/// hint of what the lift will do (`SwipeTracker`, `SwipeCatcher`).
struct SuggestionRow: View {
    let model: AppModel
    let store: SuggestionsStore
    let row: SuggestionRowModel
    let isSelected: Bool
    /// A click on the row: it takes the keyboard.
    let onTap: (String) -> Void
    @State private var tracker: SwipeTracker
    @State private var width: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        model: AppModel, store: SuggestionsStore, row: SuggestionRowModel, isSelected: Bool,
        onTap: @escaping (String) -> Void, tracker: SwipeTracker = SwipeTracker()
    ) {
        self.model = model
        self.store = store
        self.row = row
        self.isSelected = isSelected
        self.onTap = onTap
        _tracker = State(initialValue: tracker)
    }

    private var run: SuggestionRun? { store.runs[row.id] }

    var body: some View {
        content
            .offset(x: tracker.offset)
            .background(alignment: .leading) {
                if tracker.offset > 0, swipeOffers.open, let title = row.actionTitle {
                    SwipeHint(action: .open, title: title, width: tracker.offset, isArmed: tracker.armed == .open)
                }
            }
            .background(alignment: .trailing) {
                if tracker.offset < 0, swipeOffers.dismiss {
                    SwipeHint(action: .dismiss, title: Self.dismissTitle, width: -tracker.offset, isArmed: tracker.armed == .dismiss)
                }
            }
            .background(SwipeCatcher(receive: receive))
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { width = $0 })
            .help(Self.swipeHelp(row))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityActions { accessibilityActions }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                Image(systemName: row.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Self.tint(row.urgency))
                    .frame(width: 16)
                SuggestionHeadLayout {
                    text
                    trailing
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SuggestionMenu(model: model, store: store, row: row)
            }
            if store.armed == row.id {
                SuggestionConfirmation(model: model, store: store, row: row)
            }
            if let run, !run.log.isEmpty || run.isActive {
                UpdateLogView(lines: run.log, isRunning: run.isActive)
            }
        }
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, Metrics.sm)
        .coordinateSpace(.named(Self.space))
        .reportsRowBounds(row.title)
        .background(isSelected ? Palette.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
    }

    /// The whole title, wrapping; the kind; the detail, cut after `detailLines` until the row
    /// is selected; the briefing's figures.
    private var text: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            Text(verbatim: row.title)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .reportsTextFit(row.title)
            Text(verbatim: row.kindLabel)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
            if !row.detail.isEmpty {
                Text(verbatim: row.detail)
                    .font(Typography.body)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(Self.detailLineLimit(expanded: isSelected))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let figures = row.figures {
                BriefingFigures(figures: figures)
            }
        }
    }

    /// The row's button and its menu's Dismiss, for VoiceOver.
    @ViewBuilder private var accessibilityActions: some View {
        if showsButton, let title = row.actionTitle {
            Button(title, action: act)
        }
        Button(Self.dismissTitle, action: dismiss)
    }

    @ViewBuilder private var trailing: some View {
        if let run, let result = run.result {
            Chip(text: result, tone: Self.tone(run.phase), symbol: Self.resultSymbol(run.phase))
                .lineLimit(1)
                .help(result)
        } else if let run, run.isActive {
            Chip(text: run.phase == .starting ? "Starting…" : "Updating…", tone: .accent, symbol: "arrow.triangle.2.circlepath")
        } else if store.copied == row.id {
            Chip(text: "Copied", tone: .success, symbol: "checkmark")
        } else if showsButton, let title = row.actionTitle {
            Button(action: act) {
                PillLabel(title: title, symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(model.connection != .connected)
        }
    }

    func tap() {
        onTap(row.id)
    }

    func act() {
        tap()
        model.actOnSuggestion(row.id, in: store)
    }

    /// The menu's Dismiss.
    func dismiss() {
        model.suggestionKey(.dismiss, on: row.id, in: store)
    }

    /// The button shows: the row has one, no update ran or runs on it, nothing was just
    /// copied, and no command is shown.
    var showsButton: Bool {
        row.actionTitle != nil && run?.result == nil && run?.isActive != true && store.copied != row.id
            && store.armed != row.id
    }

    /// A swipe offers only what a click could do now: the button while it shows, Dismiss
    /// while the menu works; neither while the link is down.
    var swipeOffers: SwipeOffers {
        let connected = model.connection == .connected
        return SwipeOffers(open: connected && showsButton, dismiss: connected)
    }

    /// One trackpad scroll event over the row: true when it was the row's swipe.
    func receive(_ event: SwipeEvent) -> Bool {
        tracker.receive(event, width: width, offers: swipeOffers, reduceMotion: reduceMotion, commit: swiped)
    }

    /// A committed swipe: right is the button, left is Dismiss with Undo.
    func swiped(_ action: SwipeAction) {
        switch action {
        case .open: act()
        case .dismiss: model.swipeDismissSuggestion(row.id, in: store)
        }
    }

    static let dismissTitle = "Dismiss"
    /// The row's own coordinate space, where `TextFitProbe` measures its title.
    static let space = "suggestionRow"

    /// The row's tooltip: the swipes, with the keys that do the same.
    static func swipeHelp(_ row: SuggestionRowModel) -> String {
        let dismiss = "dismiss (" + SuggestionKey.hints(for: .dismissSuggestion) + ")"
        guard let title = row.actionTitle else { return "Swipe left with two fingers to " + dismiss }
        return "Swipe right with two fingers to " + title + " (" + SuggestionKey.hints(for: .actOnSuggestion) + "), left to " + dismiss
    }

    /// A detail shows this many lines until its row is selected (a click, or `j`/`k` onto it),
    /// then all of it; Escape, leaving the list, cuts it again.
    static let detailLines = 4

    static func detailLineLimit(expanded: Bool) -> Int? {
        expanded ? nil : detailLines
    }

    static func tint(_ urgency: Suggestion.Urgency) -> Color {
        switch urgency {
        case .urgent: Palette.danger
        case .soon: Palette.warning
        case .info: Palette.textSecondary
        }
    }

    static func tone(_ phase: SuggestionRun.Phase) -> ChipTone {
        switch phase {
        case .succeeded: .success
        case .failed, .refused: .danger
        case .starting, .running, .lost: .neutral
        }
    }

    static func resultSymbol(_ phase: SuggestionRun.Phase) -> String? {
        switch phase {
        case .succeeded: "checkmark"
        case .failed: "xmark"
        case .refused: "nosign"
        case .starting, .running, .lost: nil
        }
    }
}

/// The host's figures under a weekly briefing, apart from the Supervisor's text and under the
/// app's own label: they were counted by the Studio, not written by the model.
struct BriefingFigures: View {
    static let label = "Counted by Octopod"
    let figures: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.xs) {
            Image(systemName: "number")
                .font(.system(size: 10, weight: .semibold))
            Text(verbatim: Self.label + ":")
                .font(Typography.small.weight(.semibold))
            Text(verbatim: figures)
                .font(Typography.small)
                .lineLimit(3)
        }
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, Metrics.xxs)
        .background(Palette.textSecondary.opacity(0.08), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }
}

/// Before an update runs: the exact command (or the agent update), what runs with it, and
/// the buttons that send it or put it away.
struct SuggestionConfirmation: View {
    let model: AppModel
    let store: SuggestionsStore
    let row: SuggestionRowModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let command = row.command {
                Text(verbatim: command)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Metrics.sm)
                    .padding(.vertical, Metrics.xs + 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            }
            Text(verbatim: Self.note(row))
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Metrics.sm) {
                Button(action: send) {
                    PillLabel(title: "Run Update", symbol: "arrow.down.circle", key: "↩")
                }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                .disabled(model.connection != .connected)
                Button(action: cancel) {
                    PillLabel(title: "Cancel", symbol: nil, key: "esc")
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
            }
        }
        .padding(.leading, 24)
    }

    /// What the click does, said before it is made. A package update runs that package's own
    /// install scripts too (npm and pnpm lifecycle scripts, a pip build, a formula).
    static func note(_ row: SuggestionRowModel) -> String {
        if case .agent(let agent) = row.action {
            return "Updates " + agentName(agent) + " on the Studio, then restarts its idle sessions on the new version. The Studio checks the versions again first."
        }
        return "Runs on the Studio as you, without an administrator password. The package’s own install scripts run too, as they would in Terminal. The Studio checks the versions again first and runs nothing if they changed."
    }

    static func agentName(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .unknown: "the agent"
        }
    }

    func send() {
        model.actOnSuggestion(row.id, in: store)
    }

    func cancel() {
        model.leaveSuggestions(store)
    }
}

/// The row's ⋯ menu: Snooze, Dismiss and the mutes.
struct SuggestionMenu: View {
    let model: AppModel
    let store: SuggestionsStore
    let row: SuggestionRowModel

    var body: some View {
        Menu {
            Button("Snooze for a Day (s)", action: snoozeDay)
            Button("Snooze for a Week (S)", action: snoozeWeek)
            Button("Dismiss (d)", action: dismiss)
            if row.canMute {
                Divider()
                if row.muteSubject != nil {
                    Button(row.muteSubjectTitle, action: muteSubject)
                }
                Button(row.muteKindTitle, action: muteKind)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.connection != .connected)
        .help("Snooze, dismiss or stop suggesting this")
    }

    func snoozeDay() {
        model.suggestionKey(.snoozeDay, on: row.id, in: store)
    }

    func snoozeWeek() {
        model.suggestionKey(.snoozeWeek, on: row.id, in: store)
    }

    func dismiss() {
        model.suggestionKey(.dismiss, on: row.id, in: store)
    }

    func muteSubject() {
        model.muteSuggestion(row, wholeKind: false, in: store)
    }

    func muteKind() {
        model.muteSuggestion(row, wholeKind: true, in: store)
    }
}
