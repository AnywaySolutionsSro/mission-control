import MCProtocol
import SwiftUI

/// The open session's header: name, status, agent, permission mode and Git, the Conversation /
/// Terminal switch (⌘T), the secondary tools behind "…" (Review changes, Ports, Artifacts),
/// and End session with its inline confirmation. Interrupt sits here
/// only beside the terminal; in the conversation the Now card carries it.
struct SessionHeader: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    /// The session is gone: its conversation is read-only and nothing can be sent to it.
    let isEnded: Bool
    let pane: SessionPane
    /// The host runs on this Mac (artifacts are revealed, not downloaded).
    var isLocal = true

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            SessionListToggle(isListShown: model.isSessionListShown, onToggle: model.toggleSessionList)
            identity
            Spacer(minLength: Metrics.md)
            if !isEnded {
                // While "End this session?" waits, the question has the room.
                if model.endingSessionId != session.id {
                    PaneSwitch(selection: pane, onSelect: model.selectSessionPane)
                        .fixedSize()
                }
                actions
            }
        }
        .task(id: model.endingSessionId) { await model.expireEndConfirmation() }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.sm) {
                // A long name gives way (middle-truncated) before the chips do. A click
                // names the session; with siblings, its chevron opens the switcher to them.
                if !isEnded, model.renamingSessionId == session.id {
                    SessionRenameField(model: model, session: session)
                } else {
                    SessionNameSwitcher(
                        model: model, session: session, siblings: isEnded ? [] : model.siblingSessions,
                        canRename: !isEnded)
                }
                if isEnded {
                    EndedChip()
                } else {
                    StatusChip(row: session).fixedSize()
                }
                AgentBadge(agent: session.agent).fixedSize()
                PermissionBadge(mode: session.permissionMode)
            }
            context
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
        }
        .layoutPriority(-1)
    }

    /// The project's logo and name.
    private var project: some View {
        HStack(spacing: Metrics.xs + 1) {
            ProjectBadge(logos: model.logos, projectPath: session.projectPath, name: session.projectName, size: 14)
            Text(verbatim: session.projectName)
        }
    }

    /// Under the name: the project, its branch (a live session's Git chip) and the task.
    /// When room is short the task goes first, then the project (the name starts with it).
    @ViewBuilder private var context: some View {
        if isEnded {
            Text(verbatim: Self.subtitle(for: session)).truncationMode(.tail)
        } else {
            let chip = SessionGitChip(model: model, sessionId: session.id, projectPath: session.projectPath)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Metrics.sm) {
                    project
                    chip
                    Text(verbatim: session.task)
                }
                HStack(spacing: Metrics.sm) {
                    project
                    chip
                }
                chip
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if model.endingSessionId == session.id {
            VStack(alignment: .trailing, spacing: 0) {
                Text(verbatim: "End this session?")
                    .font(Typography.secondary.weight(.medium))
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.endHint)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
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
            // Review changes, Ports and Artifacts; a new one per session, so its watches follow.
            SessionMoreButton(model: model, session: session, isLocal: isLocal)
                .id(session.id)
            Button(action: model.requestEndSelected) {
                PillLabel(title: "End session", symbol: "xmark.circle", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .help("Stop the agent and close the session (⌘E, twice)")
        }
    }

    func restart() {
        model.restartSession(session.id)
    }
    /// Under "End this session?": the keyboard's way to confirm.
    static let endHint = "Press ⌘E again to end"

    /// "project · task", or the project alone.
    static func subtitle(for session: SessionRowModel) -> String {
        session.task.isEmpty ? session.projectName : session.projectName + " · " + session.task
    }
}

/// Shows the full sessions list beside the open session, or folds it away again. With the
/// list folded, the sidebar's rail of session tiles is the quick switcher.
struct SessionListToggle: View {
    let isListShown: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Metrics.controlHeight, height: Metrics.controlHeight)
        }
        .buttonStyle(IconButtonStyle(isOn: isListShown))
        .help(Self.title(isListShown: isListShown))
        .accessibilityLabel(Text(verbatim: Self.title(isListShown: isListShown)))
    }

    func toggle() {
        onToggle()
    }

    static func title(isListShown: Bool) -> String {
        isListShown ? "Hide the sessions list" : "Show all sessions"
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
