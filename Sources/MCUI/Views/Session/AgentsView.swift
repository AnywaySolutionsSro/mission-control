import MCProtocol
import SwiftUI

/// The Agents view (⌘⇧A) over the open session: the main agent, each subagent and each
/// background task, with what it is, its state, when it started, how long it ran and, for a
/// subagent, its steps. The highlighted row is the one Return opens and `x` stops. ⌃X ⌃K asks
/// "Stop every subagent and background task?" in a bar at the bottom. The keys are the
/// model's (`AppModel+AgentsView`); the hints come from `ShortcutCatalog`.
struct AgentsView: View {
    let rows: [AgentRow]
    let selectedId: String?
    let confirmingStopAll: Bool
    let now: Date
    let actions: AgentsActions
    /// A line above the keys: why nothing can be stopped here (`AppModel.inTerminalNote`).
    var note: String?

    static let width: CGFloat = 600
    static let listHeight: CGFloat = 360
    static let title = "Agents"

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // The highlighted row is kept in view.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Metrics.xxs) {
                    ForEach(rows) { row in
                        AgentRowView(row: row, isSelected: row.id == selectedId, now: now, onOpen: actions.open)
                            .id(row.id)
                    }
                }
                .scrollTargetLayout()
                .padding(Metrics.xs + 2)
            }
            .scrollPosition(id: .constant(selectedId))
            .frame(maxHeight: Self.listHeight)
            Divider()
            if confirmingStopAll {
                StopAllBar(question: AppModel.stopAllQuestion(rows), onConfirm: actions.confirmStopAll, onCancel: actions.close)
            } else {
                if let note {
                    Text(verbatim: note)
                        .font(Typography.small.weight(.semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Metrics.md)
                        .padding(.top, Metrics.sm)
                }
                footer
            }
        }
        .frame(width: Self.width)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "person.2").foregroundStyle(Palette.textTertiary).accessibilityHidden(true)
            Text(verbatim: Self.title).font(Typography.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
            Text(verbatim: Self.summary(rows)).font(Typography.secondary).foregroundStyle(Palette.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(Metrics.md)
    }

    private var footer: some View {
        Text(verbatim: Self.keysLine)
            .font(Typography.small)
            .foregroundStyle(Palette.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metrics.md)
            .padding(.vertical, Metrics.sm)
    }

    /// "2 running · 3 done".
    static func summary(_ rows: [AgentRow]) -> String {
        let others = rows.filter { $0.kind != .main }
        let running = others.filter(\.isRunning).count
        guard !others.isEmpty else { return "No subagents or background tasks" }
        return "\(running) running · \(others.count - running) finished"
    }

    /// The keys, as the shortcut table names them: "↑↓ move · ↩ open · X stop · ⌃X ⌃K stop all · esc close".
    static var keysLine: String {
        [
            KeyInput.up.display + KeyInput.down.display + " move", KeyInput.return.display + " open",
            keys(.stopAgent) + " stop", keys(.stopAllAgents) + " stop all", KeyInput.escape.display + " close",
        ].joined(separator: " · ")
    }

    /// Every key the shortcut table gives `intent`, as hints.
    static func keys(_ intent: KeyIntent) -> String {
        ShortcutCatalog.all.filter { $0.intent == intent }.map(\.hint).joined(separator: " / ")
    }
}

/// What the view's clicks do (the model's Agents intents).
struct AgentsActions {
    var open: (AgentRow) -> Void
    var confirmStopAll: () -> Void
    var close: () -> Void

    @MainActor
    init(model: AppModel) {
        open = model.openAgent
        confirmStopAll = model.confirmStopAll
        close = model.closeAgents
    }

    init(open: @escaping (AgentRow) -> Void, confirmStopAll: @escaping () -> Void, close: @escaping () -> Void) {
        self.open = open
        self.confirmStopAll = confirmStopAll
        self.close = close
    }
}

/// One row: the kind's symbol, the title, what it is with when it started, its state, and a
/// stop's progress or refusal.
struct AgentRowView: View {
    let row: AgentRow
    let isSelected: Bool
    let now: Date
    let onOpen: (AgentRow) -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                Image(systemName: Self.symbol(row.kind))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    Text(verbatim: row.title)
                        .font(Typography.body)
                        .foregroundStyle(isSelected ? Palette.accent : Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: Self.detail(row, now: now))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                    if let note = row.noteText {
                        Text(verbatim: note)
                            .font(Typography.small)
                            .foregroundStyle(Self.isRefusal(row) ? Palette.danger : Palette.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: Metrics.sm)
                Text(verbatim: row.stateLabel)
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Self.tone(row.state).foreground)
                    .fixedSize()
            }
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.vertical, 6)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: Self.accessibilityText(row, now: now)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    func open() {
        onOpen(row)
    }

    static func symbol(_ kind: AgentRow.Kind) -> String {
        switch kind {
        case .main: "sparkle"
        case .subagent: "person.2"
        case .task(let kind): BackgroundWorkView.symbol(for: kind)
        }
    }

    /// "Subagent · started 2 min 0 s ago · ran 40 s · 12 steps · 6.0k tokens · x: Interrupt turn".
    static func detail(_ row: AgentRow, now: Date) -> String {
        var parts = [row.kindLabel]
        if let started = row.startedAt {
            parts.append("started \(AgentRow.duration(now.timeIntervalSince(started))) ago")
        }
        if let elapsed = row.elapsed, !row.isRunning {
            parts.append("ran \(AgentRow.duration(elapsed))")
        }
        if let steps = row.steps {
            parts.append(steps == 1 ? "1 step" : "\(steps) steps")
        }
        if let tokens = row.tokensText {
            parts.append(tokens)
        }
        if let stop = row.stopLabel {
            parts.append(AgentsView.keys(.stopAgent) + ": " + stop)
        }
        return parts.joined(separator: " · ")
    }

    static func isRefusal(_ row: AgentRow) -> Bool {
        if case .refused = row.stopNote { return true }
        return false
    }

    static func tone(_ state: AgentRow.State) -> ChipTone {
        switch state {
        case .running: .accent
        case .waiting, .idle: .neutral
        case .needsYou: .signal
        case .done: .success
        case .failed: .danger
        case .stopped: .violet
        }
    }

    static func accessibilityText(_ row: AgentRow, now: Date) -> String {
        [row.title, row.stateLabel, detail(row, now: now), row.noteText].compactMap { $0 }.joined(separator: ", ")
    }
}

/// "Stop 2 background tasks and interrupt the turn?" with Stop all (Return) and Keep running (esc).
struct StopAllBar: View {
    let question: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            Text(verbatim: question)
                .font(Typography.secondary.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Metrics.sm)
            Button("Keep running", action: onCancel)
                .buttonStyle(.plain)
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
            Button("Stop all", action: onConfirm)
                .buttonStyle(.plain)
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.danger)
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
    }
}

/// Above the composer while anything runs besides the main agent: "2 agents running · ⌘⇧A".
/// A click opens the Agents view.
struct AgentsStrip: View {
    let count: Int
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "person.2").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                Text(verbatim: Self.text(count))
                    .font(Typography.small.weight(.semibold))
            }
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, Metrics.md)
            .padding(.vertical, Metrics.xs)
            .background(Palette.neutralSoft, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("Show this session's subagents and background tasks")
    }

    static func text(_ count: Int) -> String {
        let noun = count == 1 ? "1 agent running" : "\(count) agents running"
        return [noun, ShortcutCatalog.hint(for: .openAgents)].compactMap { $0 }.joined(separator: " · ")
    }
}
