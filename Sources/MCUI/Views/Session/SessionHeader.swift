import MCProtocol
import SwiftUI

/// The open session's header (SES1): one line with the name and short id, what the agent is
/// doing, the agent and permission mode, the project and branch, the model and context, and
/// then Interrupt, the inspector's button, "…" and End session (with its inline
/// confirmation). It never wraps: what does not fit at the session's width
/// (`SessionHeaderFit`, decided from the width alone) moves into the "…" menu, as text.
struct SessionHeader: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    /// The session is gone: its conversation is read-only and nothing can be sent to it.
    let isEnded: Bool
    /// The host runs on this Mac (artifacts are revealed, not downloaded).
    var isLocal = true
    /// How much of the line fits.
    var fit: SessionHeaderFit = .full

    @Environment(\.renderProbe) private var probe

    /// Between the line's parts.
    static let spacing: CGFloat = Metrics.sm
    /// The name gives way first, but never below this (`tightNameMinWidth` on a tight line):
    /// the fits' thresholds leave it that room.
    static let nameMinWidth: CGFloat = 120
    static let tightNameMinWidth: CGFloat = 30
    /// Between the parts of a tight line.
    static let tightSpacing: CGFloat = Metrics.xs + 2

    var body: some View {
        let _ = probe?.note(.sessionHeader)
        HStack(alignment: .center, spacing: fit.labelsButtons ? Self.spacing : Self.tightSpacing) {
            SessionListToggle(isListShown: model.isSessionListShown, onToggle: model.toggleSessionList)
            name
                .frame(minWidth: fit.labelsButtons ? Self.nameMinWidth : Self.tightNameMinWidth, alignment: .leading)
                .layoutPriority(-1)
            if isEnded {
                EndedChip()
                Text(verbatim: Self.subtitle(for: session))
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(-2)
            } else {
                facts
            }
            Spacer(minLength: Self.spacing)
            if !isEnded {
                actions
            }
        }
        .frame(minHeight: Metrics.controlHeight)
        .modifier(GitRefresh(model: model.git, target: .session(id: session.id)))
        .task(id: model.endingSessionId) { await model.expireEndConfirmation() }
    }

    // MARK: Facts

    /// A long name gives way (truncated) before anything else does. A click names the
    /// session; with siblings, its chevron opens the switcher to them.
    @ViewBuilder private var name: some View {
        if !isEnded, model.renamingSessionId == session.id {
            SessionRenameField(model: model, session: session)
        } else {
            SessionNameSwitcher(
                model: model, session: session, siblings: isEnded ? [] : model.siblingSessions, canRename: !isEnded)
        }
    }

    @ViewBuilder private var facts: some View {
        SessionActivityChip(
            store: model.timelines[session.id], session: session,
            maxWidth: SessionActivityChip.maxWidth(for: fit))
        if fit.showsChips {
            AgentBadge(agent: session.agent).fixedSize()
            PermissionBadge(mode: model.chipMode(for: session))
            RunningAgentsChip(model: model, sessionId: session.id)
        }
        if fit.showsProject {
            HStack(spacing: Metrics.xs + 1) {
                ProjectBadge(logos: model.logos, projectPath: session.projectPath, name: session.projectName, size: 14)
                Text(verbatim: session.projectName)
                    .lineLimit(1)
            }
            .font(Typography.secondary)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize()
            SessionGitChipFace(model: model, sessionId: session.id, projectPath: session.projectPath)
        }
        if fit.showsModel, let text = Self.modelText(modelName: session.modelName, contextUsed: session.contextUsed) {
            Text(verbatim: text)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
                .help("The agent's model and how much of its context window is used")
        }
    }

    // MARK: Actions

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
            RestartAction(lifecycle: model.lifecycle(for: session), onRestart: restart)
            HeaderButton(
                title: "Interrupt", symbol: "stop.fill", showsTitle: fit.labelsButtons,
                help: "Stop the agent's current turn (⌘.)", action: model.interruptSelected
            )
            .disabled(!session.canInterrupt)
            InspectorToggle(isShown: model.sessionInspector.placement.isShown, onToggle: toggleInspector)
            // Review changes, Ports and Artifacts; a new one per session, so its watches follow.
            SessionMoreButton(model: model, session: session, isLocal: isLocal, folded: folded)
                .id(session.id)
            HeaderButton(
                title: "End session", symbol: "xmark.circle", showsTitle: fit.labelsButtons,
                help: "Stop the agent and close the session (⌘E, twice)", action: model.requestEndSelected)
        }
    }

    /// What the line left out, for the top of the "…" menu; asked only while it is open.
    func folded() -> [String] {
        Self.folded(
            fit: fit, session: session, mode: model.chipMode(for: session),
            branch: model.git.info[.session(id: session.id)]?.branch,
            runningAgents: model.runningAgents(in: session.id))
    }

    func restart() {
        model.restartSession(session.id)
    }

    func toggleInspector() {
        model.toggleInspector()
    }

    // MARK: Text

    /// Under "End this session?": the keyboard's way to confirm.
    static let endHint = "Press ⌘E again to end"

    /// "project · task", or the project alone.
    static func subtitle(for session: SessionRowModel) -> String {
        session.task.isEmpty ? session.projectName : session.projectName + " · " + session.task
    }

    /// "claude-opus-5-5 · 14% context", or whichever of them is known; nil for neither.
    static func modelText(modelName: String?, contextUsed: Double?) -> String? {
        let context = contextUsed.map { "\(Int((min(1, max(0, $0)) * 100).rounded()))% context" }
        let parts = [modelName, context].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The facts a fit leaves off the line, one line each: "Claude · bypass", "2 agents running
    /// · ⇧⌘A", "project · main", "model · 14% context".
    static func folded(
        fit: SessionHeaderFit, session: SessionRowModel, mode: PermissionMode, branch: String?, runningAgents: Int = 0
    ) -> [String] {
        var lines: [String] = []
        if !fit.showsChips {
            let badge = PermissionModeStyle.of(mode).badge
            lines.append(([AgentBadge.style(for: session.agent).label] + [badge].compactMap { $0 }).joined(separator: " · "))
            // The "N agents" chip goes with the agent's chips.
            if runningAgents > 0 {
                lines.append(RunningAgentsChip.help(runningAgents))
            }
        }
        if !fit.showsProject {
            lines.append(([session.projectName] + [branch].compactMap { $0 }).joined(separator: " · "))
        }
        if !fit.showsModel, let text = modelText(modelName: session.modelName, contextUsed: session.contextUsed) {
            lines.append(text)
        }
        return lines
    }
}

/// A header button: its icon and title, or its icon alone when the line is tight (the title
/// is still its accessibility label and its help).
struct HeaderButton: View {
    let title: String
    let symbol: String
    let showsTitle: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if showsTitle {
                PillLabel(title: title, symbol: symbol, key: nil)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
            }
        }
        .buttonStyle(PillStyle(kind: .outline))
        .fixedSize()
        .help(help)
        .accessibilityLabel(Text(verbatim: title))
    }
}

/// What the agent is doing, in the status chip's colours: "idle", or "working · Run the
/// tests" with the plan's active step, or what runs in the background of an idle session.
/// Reads the timeline's plan itself, so a new plan redraws only the chip.
struct SessionActivityChip: View {
    let store: TimelineStore?
    let session: SessionRowModel
    /// The chip truncates its text to this width.
    var maxWidth: CGFloat = Self.maxWidth

    static let maxWidth: CGFloat = 220

    /// The chip's widest at `fit`: narrower as the line has less room.
    static func maxWidth(for fit: SessionHeaderFit) -> CGFloat {
        switch fit {
        case .full: maxWidth
        case .project: 180
        case .chips: 160
        case .minimal: 140
        case .tight: 90
        }
    }

    var body: some View {
        let text = Self.text(now: store?.now ?? NowModel(plan: nil), session: session)
        let style = StatusChip.style(for: session.status, background: session.showsBackground ? session.backgroundTasks.count : 0)
        Chip(text: text, tone: style.tone, symbol: style.symbol)
            .lineLimit(1)
            .truncationMode(.tail)
            // Its text's width up to `maxWidth` (truncated beyond), never wider.
            .frame(maxWidth: maxWidth, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .help(text)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Status: " + text))
    }

    /// The status, then the plan's active step or the background work when there is one.
    static func text(now: NowModel, session: SessionRowModel) -> String {
        let status = StatusChip.style(for: session.status).label
        if let active = now.activeTitle {
            return status + " · " + active
        }
        if session.showsBackground {
            return BackgroundWorkView.title(kinds: session.backgroundTasks.map(\.kind)).lowercased()
        }
        return status
    }
}

/// "2 agents" while subagents or background tasks run; a click opens the Agents view
/// (⌘⇧A). It reads the conversation's rows, which change with every streamed piece, so only
/// it redraws for them.
struct RunningAgentsChip: View {
    let model: AppModel
    let sessionId: String

    var body: some View {
        let count = model.runningAgents(in: sessionId)
        if count > 0 {
            Button(action: open) {
                Chip(text: count == 1 ? "1 agent" : "\(count) agents", tone: .accent, symbol: "person.2")
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .help(Self.help(count))
        }
    }

    /// "2 agents running · ⇧⌘A".
    static func help(_ count: Int) -> String {
        let noun = count == 1 ? "1 agent running" : "\(count) agents running"
        return [noun, ShortcutCatalog.hint(for: .openAgents)].compactMap { $0 }.joined(separator: " · ")
    }

    func open() {
        model.toggleAgents()
    }
}

/// Shows or hides the session's inspector (⌃⌘I).
struct InspectorToggle: View {
    let isShown: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Metrics.controlHeight, height: Metrics.controlHeight)
        }
        .buttonStyle(IconButtonStyle(isOn: isShown))
        .help(Self.title(isShown: isShown) + " (⌃⌘I)")
        .accessibilityLabel(Text(verbatim: Self.title(isShown: isShown)))
    }

    func toggle() {
        onToggle()
    }

    static func title(isShown: Bool) -> String {
        isShown ? "Hide the inspector" : "Show the inspector"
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
