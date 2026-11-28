import MCProtocol
import SwiftUI

/// The open session's header: name, status, agent and permission mode, the Conversation /
/// Terminal switch (⌘T), and End session with its inline confirmation. Interrupt sits here
/// only beside the terminal; in the conversation the Now card carries it.
struct SessionHeader: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    /// The session is gone: its conversation is read-only and nothing can be sent to it.
    let isEnded: Bool
    let pane: SessionPane

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            identity
            Spacer(minLength: Metrics.md)
            if !isEnded {
                PaneSwitch(selection: pane, onSelect: model.selectSessionPane)
                actions
            }
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.sm) {
                Text(verbatim: session.name)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .fixedSize()
                if isEnded {
                    EndedChip()
                } else {
                    StatusChip(status: session.status).fixedSize()
                }
                AgentBadge(agent: session.agent).fixedSize()
                PermissionBadge(mode: session.permissionMode)
                if !isEnded {
                    SessionGitChip(model: model, sessionId: session.id, projectPath: session.projectPath)
                }
            }
            Text(verbatim: Self.subtitle(for: session))
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder private var actions: some View {
        if model.endingSessionId == session.id {
            Text("End this session?")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .fixedSize()
            Button(action: model.cancelEnd) {
                PillLabel(title: "Cancel", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            Button(action: model.confirmEnd) {
                PillLabel(title: "End session", symbol: "xmark.circle.fill", key: nil)
            }
            .buttonStyle(PillStyle(kind: .deny))
        } else {
            if pane == .terminal {
                Button(action: model.interruptSelected) {
                    PillLabel(title: "Interrupt", symbol: "stop.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .disabled(!session.canInterrupt)
                .help("Stop the agent's current task (⌘.); the session stays")
            }
            RestartAction(lifecycle: model.lifecycle(for: session), onRestart: restart)
            Button(action: model.requestEndSelected) {
                PillLabel(title: "End session", symbol: "xmark.circle", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .help("Stop the agent and close the session")
        }
    }

    func restart() {
        model.restartSession(session.id)
    }

    /// "project · task", or the project alone.
    static func subtitle(for session: SessionRowModel) -> String {
        session.task.isEmpty ? session.projectName : session.projectName + " · " + session.task
    }
}

/// The status chip's place once the session is gone.
struct EndedChip: View {
    var body: some View {
        Text(verbatim: "Ended")
            .font(Typography.secondary.weight(.medium))
            .foregroundStyle(ChipTone.neutral.foreground)
            .padding(.horizontal, Metrics.sm)
            .padding(.vertical, Metrics.xxs)
            .background(ChipTone.neutral.background, in: Capsule())
            .fixedSize()
    }
}

/// The flat two-segment switch: Conversation / Terminal (⌘T).
struct PaneSwitch: View {
    let selection: SessionPane
    let onSelect: (SessionPane) -> Void

    var body: some View {
        HStack(spacing: Metrics.xxs) {
            ForEach(SessionPane.allCases, id: \.self) { pane in
                PaneSegment(pane: pane, isSelected: pane == selection, onSelect: onSelect)
            }
        }
        .padding(Metrics.xxs + 1)
        .flatLayer(Capsule(), fill: Layers.rail)
        .help("Conversation or terminal (⌘T)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "View"))
    }
}

struct PaneSegment: View {
    let pane: SessionPane
    let isSelected: Bool
    let onSelect: (SessionPane) -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: Metrics.xs + 2) {
                Image(systemName: Self.symbol(for: pane)).font(.system(size: 11, weight: .semibold))
                Text(verbatim: Self.title(for: pane))
            }
            .font(Typography.secondary.weight(.medium))
            .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
            .padding(.horizontal, Metrics.md)
            .frame(height: Metrics.controlHeight - 4)
            .background(isSelected ? Palette.neutralSoft : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? Palette.stroke : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    func select() {
        onSelect(pane)
    }

    static func title(for pane: SessionPane) -> String {
        switch pane {
        case .conversation: "Conversation"
        case .terminal: "Terminal"
        }
    }

    static func symbol(for pane: SessionPane) -> String {
        switch pane {
        case .conversation: "bubble.left.and.bubble.right"
        case .terminal: "terminal"
        }
    }
}
