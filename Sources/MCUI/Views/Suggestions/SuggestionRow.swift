import MCProtocol
import SwiftUI

/// One suggestion: its kind, title and detail, its button, and a menu with Snooze,
/// Dismiss and "Don't suggest this again". An update first shows the exact command and what
/// runs with it; only its second click (or Return) sends it. Its log then streams below in a
/// box of fixed height, and the row ends with a result chip.
struct SuggestionRow: View {
    let model: AppModel
    let store: SuggestionsStore
    let row: SuggestionRowModel
    let isSelected: Bool
    /// A click on the row: it takes the keyboard.
    let onTap: (String) -> Void

    private var run: SuggestionRun? { store.runs[row.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                Image(systemName: row.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Self.tint(row.urgency))
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    Text(verbatim: row.title)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(2)
                    Text(verbatim: Self.subtitle(row))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(2)
                    if let figures = row.figures {
                        BriefingFigures(figures: figures)
                    }
                }
                Spacer(minLength: Metrics.sm)
                trailing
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
        .background(isSelected ? Palette.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
        } else if let title = row.actionTitle, store.armed != row.id {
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

    /// "npm · 10.8.1 → 10.9.0", the kind and then the detail.
    static func subtitle(_ row: SuggestionRowModel) -> String {
        row.detail.isEmpty ? row.kindLabel : row.kindLabel + " · " + row.detail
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
