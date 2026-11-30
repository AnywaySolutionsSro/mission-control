import MCProtocol
import SwiftUI

/// The supervisor panel over the right edge of every area: it overlays the content (nothing
/// below re-lays out). Closed, a slim tab on the edge opens it; ⌘J toggles it anywhere.
struct SupervisorPanelOverlay: View {
    static let width: CGFloat = 380

    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let panel = model.supervisorPanel
        ZStack(alignment: .trailing) {
            if panel.isOpen {
                SupervisorPanel(model: model, panel: panel)
                    .frame(width: Self.width)
                    .frame(maxHeight: .infinity)
                    .padding(Metrics.windowInset)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                SupervisorEdgeTab(model: model)
                    .transition(.opacity)
            }
        }
        .animation(Self.animation(reduceMotion: reduceMotion), value: panel.isOpen)
    }

    /// The panel slides in, unless the user asked for reduced motion.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : Motion.overlay
    }
}

/// The closed panel's handle on the window's right edge.
struct SupervisorEdgeTab: View {
    let model: AppModel

    var body: some View {
        Button(action: open) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.accent)
                .frame(width: 22, height: 64)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .flatLayer(
            UnevenRoundedRectangle(topLeadingRadius: Metrics.rowRadius, bottomLeadingRadius: Metrics.rowRadius, style: .continuous),
            fill: Layers.sheet, stroke: Palette.strokeStrong)
        .help("Supervisor (⌘J)")
        .accessibilityLabel("Open the supervisor")
    }

    func open() {
        model.toggleSupervisorPanel()
    }
}

/// Header and budget, what the next message is about with the Doctor switch beside it, the
/// global thread, quick actions and the composer. In Doctor mode a note on what the doctor looks at
/// and costs replaces what the next message is about (`SupervisorDoctorViews.swift`). Until the supervisor is set up it says where to do that instead. Docked on
/// Home it has no close button and sits flat beside the content instead of floating over it.
struct SupervisorPanel: View {
    let model: AppModel
    let panel: SupervisorPanelStore
    var isDocked = false
    /// The thread and the composer are at most this wide, centred (the Supervisor page's
    /// main column, so a line stays readable); nil fills the panel.
    var maxContentWidth: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            SupervisorPanelHeader(model: model, isDocked: isDocked)
            if model.supervisorPanelBudget?.state == .notConfigured {
                SupervisorPanelNotConfigured()
            } else {
                VStack(alignment: .leading, spacing: Metrics.md) {
                    HStack(spacing: Metrics.xs + 2) {
                        if panel.isDoctor {
                            SupervisorDoctorNote(project: model.panelContextProject?.name)
                        } else {
                            SupervisorContextChip(model: model, panel: panel)
                        }
                        SupervisorDoctorSwitch(model: model)
                    }
                    SupervisorPanelThread(model: model, panel: panel)
                    SupervisorQuickActions(model: model)
                    SupervisorPanelComposer(model: model, panel: panel, isDocked: isDocked)
                        .background { ComposerTopReader() }
                }
                .frame(maxWidth: maxContentWidth ?? .infinity)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(Metrics.lg)
        // Never narrower than the cards' text is measured at (`CardTextLayout`).
        .frame(minWidth: CardTextLayout.minPanelWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Floating, opaque: the content must not show through. Docked, a flat layer like Home's cards.
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous),
            fill: isDocked ? Layers.panel : Layers.sheet, floating: !isDocked)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Supervisor")
    }
}

struct SupervisorPanelHeader: View {
    let model: AppModel
    var isDocked = false

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "sparkles")
                .foregroundStyle(Palette.accent)
            Text("Supervisor")
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Metrics.sm)
            if let budget = model.supervisorPanelBudget {
                Chip(text: budget.label, tone: BudgetPill.tone(budget.tone))
                    .help(budget.reason)
            }
            NewConversationButton(model: model, thread: ThreadMessage.globalThread)
            if isDocked {
                KeyCap(label: "⌘J")
                    .help("⌘J types to the supervisor")
            } else {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.textTertiary)
                .help("Close the supervisor (⌘J)")
                .accessibilityLabel("Close the supervisor")
            }
        }
    }

    func close() {
        model.closeSupervisorPanel()
    }
}

/// "Looking at: Inbox · …", which the user can remove (send without context) or pin (keep
/// it while moving elsewhere); removed, it offers to attach what is on screen again.
struct SupervisorContextChip: View {
    let model: AppModel
    let panel: SupervisorPanelStore

    var body: some View {
        HStack(spacing: Metrics.xs + 2) {
            Image(systemName: Self.symbol(panel.contextMode))
                .font(.system(size: 9, weight: .bold))
            if let project = model.panelContextProject {
                ProjectBadge(logos: model.logos, projectPath: project.path, name: project.name, size: 14)
            }
            Text(verbatim: Self.text(panel.contextMode, label: model.panelContextLabel))
                .font(Typography.small.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Metrics.xs)
            switch panel.contextMode {
            case .removed:
                chipButton("Attach", symbol: "plus", help: "Attach what you're looking at", action: follow)
            case .pinned:
                chipButton(nil, symbol: "pin.slash", help: "Unpin: follow what you're looking at", action: follow)
                chipButton(nil, symbol: "xmark", help: "Send without context", action: remove)
            case .following:
                chipButton(nil, symbol: "pin", help: "Pin: keep this while you look elsewhere", action: pin)
                chipButton(nil, symbol: "xmark", help: "Send without context", action: remove)
            }
        }
        .foregroundStyle(panel.contextMode == .removed ? Palette.textTertiary : Palette.accent)
        .padding(.horizontal, Metrics.sm + 2)
        .padding(.vertical, 6)
        .background(panel.contextMode == .removed ? Palette.neutralSoft : Palette.accentSoft, in: Capsule())
    }

    private func chipButton(_ title: String?, symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
                if let title {
                    Text(verbatim: title).font(Typography.small.weight(.semibold))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    static func symbol(_ mode: SupervisorPanelStore.ContextMode) -> String {
        switch mode {
        case .following: "eye"
        case .pinned: "pin.fill"
        case .removed: "eye.slash"
        }
    }

    static func text(_ mode: SupervisorPanelStore.ContextMode, label: String) -> String {
        switch mode {
        case .removed: "No context attached"
        case .pinned: "Pinned: " + label
        case .following: "Looking at: " + label
        }
    }

    func follow() {
        model.followPanelContext()
    }

    func remove() {
        model.removePanelContext()
    }

    func pin() {
        model.pinPanelContext()
    }
}

/// The global thread, bubbles as in the session view; the user's show what they were
/// looking at when they sent them. While a side column beside it moves
/// (`conversationWidthChange`, the Supervisor page's goals column), its messages hold one
/// width, as a session's conversation does (`ConversationList.Seen.heldWidth`), and rewrap
/// once when the move settles.
struct SupervisorPanelThread: View {
    let model: AppModel
    let panel: SupervisorPanelStore
    @State private var hold = ConversationList.Seen()
    @Environment(\.conversationWidthChange) private var widthChange

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.md) {
                if panel.thread.isEmpty {
                    Text(verbatim: Self.placeholder(panel))
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.horizontal, Metrics.xs)
                }
                ForEach(panel.thread) { message in
                    SupervisorBubble(message: message)
                    if let proposal = message.cleanup {
                        CleanupProposalCard(model: model, messageId: message.id, proposal: proposal)
                    }
                    if let card = model.assistantCard(messageId: message.id, action: message.action) {
                        AssistantCard(model: model, messageId: message.id, kind: card, surface: .panel)
                    } else if !ThreadActionCards.kinds(message.actions, surface: .panel).isEmpty {
                        ThreadActionCards(model: model, messageId: message.id, proposals: message.actions, surface: .panel)
                    }
                }
                if let draft = model.threadStreams.draft(for: ThreadMessage.globalThread) {
                    ThreadDraftRow(draft: draft)
                } else if panel.isAwaitingReply {
                    HStack(spacing: Metrics.sm) {
                        ProgressView().controlSize(.small)
                        Text("Supervisor is thinking…")
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                    }
                    .padding(.horizontal, Metrics.xs)
                }
            }
            .padding(.vertical, Metrics.xxs)
            .modifier(HoldsWidth(width: hold.heldWidth(change: widthChange)))
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width, action: widthChanged)
        .scrollIndicators(.never)
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: .infinity)
    }

    /// The thread's width, for the next hold.
    func widthChanged(_ width: CGFloat) {
        hold.width = width
    }

    static func placeholder(_ panel: SupervisorPanelStore) -> String {
        guard panel.hasLoaded else { return "Loading the supervisor’s thread…" }
        return panel.isDoctor
            ? "Ask why an agent misbehaves: hooks, MCP servers, settings, sign-in. The doctor reads and advises; it changes nothing."
            : "Ask about anything on screen: an approval, a session, your decisions. The supervisor only ever advises."
    }
}

struct SupervisorBubble: View {
    let message: SupervisorBubbleModel

    private var isUser: Bool { message.role == .user }

    var body: some View {
        HStack(spacing: 0) {
            if isUser {
                Spacer(minLength: Metrics.xxl)
            }
            VStack(alignment: isUser ? .trailing : .leading, spacing: Metrics.xs) {
                if let label = message.contextLabel {
                    Label {
                        Text(verbatim: label).lineLimit(1)
                    } icon: {
                        Image(systemName: "eye")
                    }
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                }
                bubble
            }
            if !isUser {
                Spacer(minLength: Metrics.xxl)
            }
        }
    }

    @ViewBuilder private var bubble: some View {
        let text = ProjectMarkdown(text: message.body, font: Typography.body, color: Palette.textPrimary, rendersMarkdown: !isUser)
            .padding(.horizontal, Metrics.md + 2)
            .padding(.vertical, Metrics.sm + 2)
        if isUser {
            text.flatLayer(BubbleShape.user(), fill: Palette.accentSoft, stroke: Palette.accent.opacity(0.25))
        } else {
            text.flatLayer(BubbleShape.assistant())
        }
    }
}

/// One-tap questions about what the panel is about.
struct SupervisorQuickActions: View {
    let model: AppModel

    var body: some View {
        let actions = model.supervisorQuickActions
        if !actions.isEmpty {
            VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                ForEach(actions) { action in
                    SupervisorQuickActionButton(model: model, action: action)
                }
            }
        }
    }
}

struct SupervisorQuickActionButton: View {
    let model: AppModel
    let action: SupervisorQuickAction

    var body: some View {
        Button(action: send) {
            Label(action.title, systemImage: action.symbol)
                .font(Typography.small.weight(.semibold))
                .lineLimit(1)
        }
        .buttonStyle(PillStyle(kind: .outline))
        .disabled(!model.canSendSupervisorMessage)
    }

    func send() {
        model.sendSupervisorQuickAction(action)
    }
}

/// Shown instead of the thread until the supervisor has its key.
struct SupervisorPanelNotConfigured: View {
    var body: some View {
        VStack(spacing: Metrics.md) {
            Image(systemName: "sparkles")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 56, height: 56)
                .background(Palette.neutralSoft, in: Circle())
            Text("The supervisor isn’t set up")
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
            Text("Once it is, ask it about whatever you're looking at: an approval, a session, your decisions. It only ever advises.")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
            SettingsLink {
                PillLabel(title: "Set up in Settings", symbol: "gearshape", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Where the composer's top is in the Supervisor page's columns (`SupervisorPageColumns.space`),
/// so a column shown over the thread ends above it.
struct ComposerTopKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

struct ComposerTopReader: View {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: ComposerTopKey.self, value: proxy.frame(in: .named(SupervisorPageColumns.space)).minY)
        }
    }
}
