import MCProtocol
import SwiftUI

/// Under the Now card's title of an idle session with work running in the background:
/// that the agent continues by itself when it ends, and on request what runs (the command
/// or the agent's description, as the terminal's "1 shell still running" would list it).
struct BackgroundWorkView: View {
    let tasks: [BackgroundTaskRow]
    let agent: AgentKind
    let isExpanded: Bool
    let onToggle: () -> Void
    /// Stops one task (`SessionCommand.stopTask`); nil leaves Stop out.
    var onStop: ((String) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.sm) {
                Text(verbatim: Self.note(agent: agent, count: tasks.count))
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Button(action: toggle) {
                    Label(Self.toggleLabel(expanded: isExpanded), systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .labelStyle(.titleAndIcon)
                        .font(Typography.small.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
                .help(isExpanded ? "Hide what runs in the background" : "Show what runs in the background")
                .fixedSize()
            }
            if isExpanded {
                VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                    ForEach(tasks) { task in
                        line(task)
                    }
                }
                .padding(.horizontal, Metrics.md)
                .padding(.vertical, Metrics.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.neutralSoft, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func line(_ task: BackgroundTaskRow) -> some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: Self.symbol(for: task.kind))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(verbatim: task.summary)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(task.summary)
            if let onStop {
                Spacer(minLength: Metrics.sm)
                BackgroundStopButton(task: task, onStop: onStop)
            }
        }
    }

    func toggle() {
        onToggle()
    }

    // MARK: Text

    /// "Idle · 1 background shell running", "Idle · 2 background agents running", or tasks
    /// when the kinds differ.
    static func title(kinds: [BackgroundTaskInfo.Kind]) -> String {
        let count = kinds.count
        let noun: String = switch Set(kinds) {
        case [.shell]: "shell"
        case [.agent]: "agent"
        default: "task"
        }
        return "Idle · \(count) background \(noun)\(count == 1 ? "" : "s") running"
    }

    /// "Claude continues when it finishes".
    static func note(agent: AgentKind, count: Int) -> String {
        AgentBadge.style(for: agent).label + (count == 1 ? " continues when it finishes" : " continues when they finish")
    }

    static func toggleLabel(expanded: Bool) -> String {
        expanded ? "Hide" : "Show"
    }

    static func symbol(for kind: BackgroundTaskInfo.Kind) -> String {
        switch kind {
        case .shell: "terminal"
        case .agent: "person.2"
        case .unknown: "gearshape"
        }
    }
}

/// Stop on one background task (`SessionCommand.stopTask`).
struct BackgroundStopButton: View {
    static let title = "Stop"
    static let help = "Stop this background task; the session stays"

    let task: BackgroundTaskRow
    let onStop: (String) -> Void

    var body: some View {
        Button(Self.title, action: stop)
            .buttonStyle(.plain)
            .font(Typography.small.weight(.semibold))
            .foregroundStyle(Palette.accent)
            .help(Self.help)
            .accessibilityLabel(Text(verbatim: Self.title + " " + task.summary))
    }

    func stop() {
        onStop(task.id)
    }
}

/// The Now card's indicator while the session idles on background work: the idle disc
/// with a quietly cycling ellipsis (still under Reduce Motion).
struct BackgroundMedallion: View {
    let diameter: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 16, weight: .semibold))
            .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
            .foregroundStyle(ChipTone.neutral.foreground)
            .frame(width: diameter, height: diameter)
            .background(ChipTone.neutral.background, in: Circle())
            .accessibilityHidden(true)
    }
}
