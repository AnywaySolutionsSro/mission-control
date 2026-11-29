import MCProtocol
import SwiftUI

/// The open session: its header, then either the conversation (Now card, the conversation
/// list, this session's approvals, the composer) or the raw terminal (⌘T).
///
/// The conversation is what the keyboard drives by default: the window keeps its shortcut
/// keys (`j`/`k` turns, `r`/⌘L the composer). The terminal takes the keyboard while shown.
struct SessionView: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    let host: HostAddress?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The conversation's reading column, as in the mockup.
    static let columnWidth = ConversationList.maxContentWidth

    /// The session is gone (its conversation is kept while shown, read-only).
    private var isEnded: Bool { model.selectedSession == nil }

    /// The vertical rhythm between the header, the Now card, the conversation, the
    /// approvals and the composer.
    static let spacing: CGFloat = Metrics.lg

    var body: some View {
        let pane = isEnded ? SessionPane.conversation : model.sessionPane
        VStack(spacing: Self.spacing) {
            SessionHeader(model: model, session: session, isEnded: isEnded, pane: pane, isLocal: host == nil)
                .column()
            switch pane {
            case .conversation: conversation.attachmentDropArea(actions: dropActions, isEnabled: acceptsDrops)
            case .terminal: terminal.column()
            }
        }
        .overlay(alignment: .top) { commandTransients }
    }

    // MARK: Commands

    /// The palette (⌘K) or a row's argument sheet, over this session only, on a backdrop
    /// that closes them on a click and outlasts their exit.
    private var commandTransients: some View {
        ZStack(alignment: .top) {
            if let backdrop = model.commandBackdrop, backdrop.sessionId == session.id {
                CommandBackdropView(backdrop: backdrop, onTap: model.tapBackdrop)
            }
            if let request = model.commandArgument, request.sessionId == session.id {
                CommandArgumentSheet(request: request, actions: ArgumentActions(model: model))
                    .padding(.top, 72)
                    .transition(CommandMotion.transition(reduceMotion: reduceMotion))
            } else if let palette = model.palette, palette.sessionId == session.id {
                CommandPaletteView(state: palette, actions: PaletteActions(model: model))
                    .padding(.top, 72)
                    .transition(CommandMotion.transition(reduceMotion: reduceMotion))
            }
        }
        .animation(CommandMotion.animation(reduceMotion: reduceMotion), value: model.commandBackdrop)
        .task(id: model.commandBackdrop, model.lingerBackdrop)
    }

    // MARK: Conversation

    /// Drops attach only while the composer is live.
    private var acceptsDrops: Bool {
        ConversationPhase.composerState(isEnded: isEnded, isConnected: model.canWriteToSession) == .live
    }

    private var dropActions: AttachmentActions {
        AttachmentActions(add: model.addComposerAttachments, remove: model.removeComposerAttachment)
    }

    /// Everything sits on the one reading column; only the conversation's scroll view runs
    /// the full width, so it scrolls from anywhere while its rows stay on the column.
    private var conversation: some View {
        // This session's own timeline, never whatever happens to be selected.
        let store = model.timelines[session.id]
        return VStack(spacing: Self.spacing) {
            if !isEnded, model.lifecycle(for: session).needsLogin {
                NeedsLoginBanner(agent: session.agent, onSignIn: signIn)
                    .column()
            }
            // An ended session has no "now" (its last status would mislead); the header says Ended.
            if !isEnded {
                NowCard(
                    now: store?.now ?? NowModel(plan: nil),
                    session: session,
                    modelName: session.modelName,
                    contextUsed: session.contextUsed,
                    canInterrupt: session.canInterrupt,
                    onInterrupt: model.interruptSelected
                )
                .column()
            }
            ConversationBody(model: model, session: session, store: store)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, -ConversationList.gutter)
                .artifactMentions(model.artifacts, sessionId: session.id, isLocal: host == nil)
            if !isEnded, !model.signIn.cards(for: session.id).isEmpty {
                SignInCards(model: model.signIn, sessionId: session.id)
                    .column()
            }
            if session.needsTerminal, !isEnded {
                NeedsTerminalBar(onOpen: model.openTerminalPane)
                    .column()
            }
            if !model.sessionDecisions(for: session.id).isEmpty {
                InlineApprovals(model: model, sessionId: session.id)
                    .column()
            }
            if let output = model.commandOutputs[session.id] {
                CommandOutputView(
                    output: output, canConfirmRewind: model.canConfirmRewind(sessionId: session.id),
                    actions: OutputActions(model: model, sessionId: session.id))
                    .column()
            }
            composer
                .column()
        }
    }

    @ViewBuilder private var composer: some View {
        switch ConversationPhase.composerState(isEnded: isEnded, isConnected: model.canWriteToSession) {
        case .ended:
            SessionEndedBar(onResume: resume)
        case .live:
            composer(disabledReason: nil)
        case .disconnected:
            composer(disabledReason: Composer.disconnected)
        }
    }

    private func composer(disabledReason: String?) -> Composer {
        Composer(
            text: draft,
            isFocused: $model.isComposerFocused,
            agent: session.agent,
            // A switch in flight shows at once (`AppModel+Modes`).
            permissionMode: model.chipMode(for: session),
            // Hidden until the agent's status line has reported them.
            modelName: session.modelName,
            contextUsed: session.contextUsed,
            isSending: model.attachments.uploading.contains(session.id),
            disabledReason: disabledReason,
            menus: menus,
            attachments: model.attachments.attachments(for: session.id),
            attachmentActions: AttachmentActions(add: addAttachments, remove: removeAttachment),
            onCycleMode: cycleMode,
            bypassConfirmation: bypassConfirmation,
            commandIndex: model.paletteIndex(for: session.id),
            caretRequest: model.composerCaretRequest,
            onSend: model.sendComposer
        )
    }

    /// ⇧⇥ and the mode chip, while the session's catalog has modes to cycle.
    var cycleMode: (() -> Void)? {
        guard model.canCycleMode(sessionId: session.id) else { return nil }
        let (model, id) = (model, session.id)
        return { model.cycleMode(sessionId: id) }
    }

    /// "Allow everything?" while this session's switch to it waits for a yes.
    var bypassConfirmation: BypassConfirmation? {
        guard model.pendingBypassConfirmation == session.id else { return nil }
        return BypassConfirmation(confirm: model.confirmBypass, cancel: model.cancelBypass)
    }

    /// This session's draft, bound to the session rather than to the selection: a late
    /// report from this editor never writes into another session's draft.
    var draft: Binding<String> {
        let (model, id) = (model, session.id)
        return Binding(get: { model.composerDraft(for: id) }, set: { model.setComposerDraft($0, for: id) })
    }

    /// A paste, drop or pick on this composer attaches to this session, even when it loads
    /// after the selection moved on.
    func addAttachments(_ candidates: [AttachmentCandidate]) {
        model.addComposerAttachments(candidates, to: session.id)
    }

    func removeAttachment(_ id: UUID) {
        model.removeComposerAttachment(id, from: session.id)
    }

    /// The chips' menus, once the host reports what the session can change.
    var menus: ComposerMenus? {
        let choices = model.menuChoices(for: session)
        guard choices.lifecycle.isKnown else { return nil }
        return ComposerMenus(
            lifecycle: choices.lifecycle,
            open: model.composerMenu,
            actions: ComposerMenuActions(
                toggle: model.toggleComposerMenu,
                chooseModel: model.chooseSessionModel,
                chooseEffort: model.chooseSessionEffort,
                restart: restart,
                signIn: signIn),
            modelsFromCatalog: choices.modelsFromCatalog,
            effortsFromCatalog: choices.effortsFromCatalog)
    }

    func signIn() {
        model.closeComposerMenu()
        model.beginLogin(session.agent)
    }

    func restart() {
        model.closeComposerMenu()
        model.restartSession(session.id)
    }

    func resume() {
        model.resumeEnded(session)
    }

    // MARK: Terminal

    private var terminal: some View {
        let panel = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        return TerminalPane(sessionName: session.rawName, host: host)
            .padding(Metrics.sm)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.terminal, in: panel)
            .overlay(panel.strokeBorder(Palette.stroke, lineWidth: 1))
            .id(session.id)
    }
}

extension View {
    /// Centres this view on the session view's reading column.
    func column() -> some View {
        frame(maxWidth: SessionView.columnWidth)
            .frame(maxWidth: .infinity)
    }
}

/// What the conversation area shows for the store's state.
enum ConversationPhase: Equatable {
    case loading, empty, rows
    case unavailable(String)

    /// Rows win over every state but unavailable; with none, a ready (or ended)
    /// conversation is empty, anything else (no store yet included) is still loading.
    @MainActor static func of(_ store: TimelineStore?, hasQueued: Bool = false) -> ConversationPhase {
        guard let store else { return .loading }
        if case .unavailable(let message) = store.state {
            return .unavailable(message)
        }
        if !store.visibleRows.isEmpty || hasQueued {
            return .rows
        }
        switch store.state {
        case .ready, .ended: return .empty
        case .idle, .loading, .unavailable: return .loading
        }
    }

    /// The empty state's title and message, for a live or an ended session.
    static func emptyText(isEnded: Bool) -> (title: String, message: String) {
        if isEnded {
            return ("No messages", "This session ended before anything was said.")
        }
        return ("No messages yet", "Send the first one below. Replies and tool calls show up here.")
    }

    enum ComposerState: Equatable {
        case live, disconnected, ended
    }

    static func composerState(isEnded: Bool, isConnected: Bool) -> ComposerState {
        if isEnded {
            return .ended
        }
        return isConnected ? .live : .disconnected
    }
}

/// The conversation area: the list, or its loading, empty or unavailable state.
struct ConversationBody: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    let store: TimelineStore?

    var body: some View {
        switch ConversationPhase.of(store, hasQueued: !model.pendingInputs(for: session.id).isEmpty) {
        case .rows:
            if let store {
                list(store)
            }
        case .loading:
            ConversationSkeleton()
        case .empty:
            let text = ConversationPhase.emptyText(isEnded: model.selectedSession == nil)
            EmptyStateView(symbol: "bubble.left.and.bubble.right", title: text.title, message: text.message)
        case .unavailable:
            EmptyStateView(
                symbol: "text.bubble",
                title: "Conversation view isn't available from this host",
                message: "The host can't read this agent's conversation. The terminal still shows the session.",
                action: EmptyStateAction(title: "Open terminal", symbol: "terminal", perform: model.openTerminalPane)
            )
        }
    }

    func list(_ store: TimelineStore) -> ConversationList {
        ConversationList(
            rows: store.visibleRows,
            hasEarlier: store.hiddenCount > 0,
            follow: TailFollowInput(
                isFollowing: store.follower.isFollowing,
                unseenCount: store.follower.unseenCount,
                onUserScroll: scrolled,
                onJumpToLatest: jumpedToLatest
            ),
            agentName: AgentBadge.style(for: session.agent).label,
            cursorId: model.activeTurnCursor,
            pending: model.pendingChips(for: session.id),
            pendingActions: PendingInputActions(takeBack: takeBack, sendAgain: sendAgain),
            attachments: model.sentAttachments,
            expansion: model.stripExpansion(for: store),
            onToggleStrip: toggleStrip,
            onShowEarlier: store.showEarlier
        )
    }

    func toggleStrip(_ stripId: String) {
        model.toggleToolStrip(stripId, in: session.id)
    }

    /// The list reports for its own session (it may still report as it goes away).
    func scrolled(nearBottom: Bool) {
        model.conversationScrolled(nearBottom: nearBottom, in: session.id)
    }

    func jumpedToLatest() {
        model.conversationJumpedToLatest(in: session.id)
    }

    /// A pending message's buttons act on this session's message.
    func takeBack(_ id: UUID) {
        model.cancelSent(id, sessionId: session.id)
    }

    func sendAgain(_ id: UUID) {
        model.sendAgain(id, sessionId: session.id)
    }
}

/// Three placeholder bubbles while the first answer to a watch is on its way.
struct ConversationSkeleton: View {
    static let sample = Date(timeIntervalSince1970: 0)

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationList.rowSpacing) {
            UserBubble(text: "A request of about this length, on one line", at: Self.sample)
            AssistantBubble(
                text: "A reply that runs a little longer, over two lines or so, while the conversation loads from the host.",
                at: Self.sample,
                agentName: "Agent"
            )
            UserBubble(text: "A short follow-up", at: Self.sample)
            Spacer(minLength: 0)
        }
        .padding(.vertical, Metrics.sm)
        .padding(.horizontal, ConversationList.gutter)
        .frame(maxWidth: ConversationList.maxContentWidth + 2 * ConversationList.gutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Loading the conversation"))
    }
}

/// Shown over the composer while the host cannot drive the session (`needsTerminal`): what
/// it shows has to be answered in its terminal.
struct NeedsTerminalBar: View {
    static let title = "This session is waiting in its terminal"
    static let message = "It shows something only you can answer there. The conversation carries on afterwards."

    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.warning)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Self.title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.message)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            Button(action: onOpen) {
                PillLabel(title: "Open terminal", symbol: "terminal", key: "⌘T")
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
    }
}

/// The composer's place once the session is gone, with Resume: a new session that
/// continues this conversation.
struct SessionEndedBar: View {
    let onResume: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "stop.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Palette.textTertiary)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Composer.ended)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: "Its conversation stays here to read. Resume it to carry on where it stopped.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
            Spacer(minLength: 0)
            Button(action: onResume) {
                PillLabel(title: "Resume", symbol: "clock.arrow.circlepath", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .help("Start a new session that continues this conversation")
        }

        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .combine)
    }
}
