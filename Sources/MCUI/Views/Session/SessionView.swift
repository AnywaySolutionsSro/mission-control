import MCProtocol
import SwiftUI

/// The open session: its one-line header, then either the conversation (notices, the
/// conversation list, this session's approvals, the composer) with the inspector beside it
/// or over its trailing edge (SES1), or, while the conversation is handed to a terminal
/// (`SessionInfo.drive`), that terminal and the bar that returns it.
///
/// The session's width decides the header's fit, and the window's whether the inspector can
/// be a column (`SessionWidthClass`): read from the widths alone and written to the model only
/// when a threshold is crossed, so a gliding panel changes nothing on most frames. The inspector's
/// column moves like the sessions list (FEEL1's `PanelMotion`): its width animates and the
/// conversation holds its text width until the move settles.
///
/// The composer has the keyboard when a session opens (`FocusCoordinator`); ⌘L moves it to
/// the conversation and back (`j`/`k` turns there). The terminal takes the keyboard while
/// shown; ⌘T hands the conversation back.
///
/// VoiceOver reads the regions in `SessionRegion`'s order: header, banners, conversation,
/// pending approval, composer.
struct SessionView: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    let host: HostAddress?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.renderProbe) private var probe
    /// The inspector's column as drawn: open or closed, and moving.
    @State private var inspectorColumn: PanelMotion
    /// Whether the session was wide when the column last moved; a change is a resize.
    @State private var laidOutWide: Bool?

    init(model: AppModel, session: SessionRowModel, host: HostAddress?) {
        self.model = model
        self.session = session
        self.host = host
        _inspectorColumn = State(initialValue: PanelMotion(isOpen: model.sessionInspector.placement == .column))
        _laidOutWide = State(initialValue: model.sessionInspector.widthClass?.isWide)
    }

    /// The conversation's reading column, as in the mockup.
    static let columnWidth = ConversationList.maxContentWidth

    /// The session is gone (its conversation is kept while shown, read-only).
    private var isEnded: Bool { model.selectedSession == nil }

    static let signInLabel = "Sign-in pages"
    static let commandOutputLabel = "Command answer"

    /// The vertical rhythm between the header, the Now card, the conversation, the
    /// approvals and the composer.
    static let spacing: CGFloat = Metrics.lg

    var body: some View {
        let _ = probe?.note(.sessionView)
        VStack(spacing: Metrics.md) {
            SessionHeader(
                model: model, session: session, isEnded: isEnded, isLocal: host == nil,
                fit: model.sessionInspector.widthClass?.fit ?? .full
            )
            // The header takes the width offered whatever its line needs, so the width read
            // below is the session's own and never one a too-full line pushed out.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .region(.header)
            // The bar and the composer swap in the same update as the drive.
            if !isEnded, model.isInTerminal(session.id) {
                terminal.column()
                TerminalHandoffBar(
                    agent: session.agent, isReturning: model.isHandingOff(session.id), onReturn: returnFromTerminal)
                    .column()
            } else {
                HStack(alignment: .top, spacing: 0) {
                    conversation
                        .attachmentDropArea(actions: dropActions, isEnabled: acceptsDrops)
                        .fillsProposal()
                        .modifier(AddsWidthChange(inner: inspectorColumn.widthChange(narrowingBy: SessionInspectorLayout.columnTravel)))
                    inspectorSlot
                }
            }
        }
        .onGeometryChange(for: SessionWidthClass.self, of: Self.widthClass, action: resized)
        .onChange(of: isColumnOpen, inspectorChanged)
        .animation(InspectorMotion.overlay(reduceMotion: reduceMotion), value: isOverlaid)
        .overlay(alignment: .top) { commandTransients }
        .sheet(isPresented: isPanelShown, content: panelSheet)
        // Each session has its own view: it cross-fades with the next one, inert as it goes.
        .crossFadesAsSession()
    }

    // MARK: Inspector

    /// The inspector is a column now (the model's answer; the drawn one follows it).
    private var isColumnOpen: Bool {
        !isEnded && model.sessionInspector.placement == .column
    }

    private var isOverlaid: Bool {
        !isEnded && model.sessionInspector.placement == .overlay
    }

    /// The session's width, and the window's: the session's trailing edge is the page's, an
    /// inset from the window's edge.
    nonisolated static func widthClass(_ proxy: GeometryProxy) -> SessionWidthClass {
        SessionWidthClass(width: proxy.size.width, windowWidth: proxy.frame(in: .global).maxX + Metrics.contentInset)
    }

    func resized(to widthClass: SessionWidthClass) {
        model.sessionResized(to: widthClass)
    }

    /// The column glides open or shut when it is toggled. When the session crosses the
    /// column's width (a resize) or is first laid out, it snaps, as under Reduce Motion.
    func inspectorChanged() {
        let isWide = model.sessionInspector.widthClass?.isWide
        let crossed = isWide != laidOutWide
        laidOutWide = isWide
        PanelMotion.move(
            $inspectorColumn, to: isColumnOpen,
            animation: crossed ? nil : PanelMotion.animation(reduceMotion: reduceMotion))
    }

    /// The inspector at its full width always, at the leading edge of a column whose width
    /// moves: clipped to its column, inert from the first frame of its closing, and gone once
    /// closed (like the sessions list).
    @ViewBuilder private var inspectorSlot: some View {
        let open = inspectorColumn.isOpen
        if !isEnded, SessionsBoard.isListBuilt(inspectorColumn) {
            SessionInspector(model: model, session: session, isLocal: host == nil)
                .padding(.leading, SessionInspectorLayout.gap)
                .frame(width: open ? SessionInspectorLayout.columnTravel : 0, alignment: .leading)
                .clipped()
                .opacity(open ? 1 : 0)
                .modifier(Inert(isInert: !SessionsBoard.listTakesInput(inspectorColumn)))
        }
    }

    /// On a narrow window: the inspector over the trailing edge of the conversation's list,
    /// as tall as the list; the notices, the approvals and the composer stay uncovered.
    @ViewBuilder private var inspectorOverlay: some View {
        if isOverlaid {
            SessionInspector(model: model, session: session, isLocal: host == nil, isOverlay: true)
                // Its edge lines up with the composer's (the list reaches into the gutter).
                .padding(.trailing, ConversationList.gutter)
                .transition(InspectorMotion.overlayTransition(reduceMotion: reduceMotion))
        }
    }

    // MARK: Commands

    /// The palette (⌘K), a row's argument sheet or the Agents view (⌘⇧A), over this session
    /// only, on a backdrop that closes them on a click and outlasts their exit.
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
            } else if let open = model.agentsView.open, open.sessionId == session.id {
                agents(open)
                    .padding(.top, 72)
                    .transition(CommandMotion.transition(reduceMotion: reduceMotion))
            }
        }
        .animation(CommandMotion.animation(reduceMotion: reduceMotion), value: model.commandBackdrop)
        .task(id: model.commandBackdrop, model.lingerBackdrop)
    }

    /// The Agents view (⌘⇧A) over this session.
    func agents(_ open: AgentsViewState.Open) -> AgentsView {
        let rows = model.agentRows(for: session.id)
        return AgentsView(
            rows: rows, selectedId: model.agentsView.selectedIndex(in: rows).map { rows[$0].id },
            confirmingStopAll: open.confirmingStopAll, now: model.now, actions: AgentsActions(model: model),
            note: model.isInTerminal(session.id) ? AppModel.inTerminalNote : nil)
    }

    // MARK: Panels

    /// A panel of this session is open (never another session's).
    var isPanelShown: Binding<Bool> {
        let (model, id) = (model, session.id)
        return Binding(get: { model.panels.open?.sessionId == id }, set: { if !$0 { model.closePanel() } })
    }

    @ViewBuilder func panelSheet() -> some View {
        if let open = model.panels.open, open.sessionId == session.id {
            SessionPanelSheet(
                panel: open.panel, state: model.panels.state(open.panel, sessionId: session.id), agent: session.agent,
                signIn: model.mcpSignIn(sessionId: session.id), signInTitle: model.mcpSignInTitle(for: session.agent),
                isOffline: model.connection != .connected, now: model.now, onSignIn: signInMcp, onClose: model.closePanel,
                onManageMcp: manageMcpAction, onOpenMcp: openMcpPage, mcpOff: model.mcpOffNames(session.agent))
        }
    }

    /// "Manage servers…", only with a Studio that serves it.
    var manageMcpAction: (() -> Void)? {
        guard model.mcpServersUnavailable == nil else { return nil }
        return manageMcp
    }

    func manageMcp() {
        model.openMcpServers(forSession: session.id)
    }

    func openMcpPage() {
        model.openMcpPage(sessionId: session.id)
    }

    func signInMcp(_ server: String) {
        model.signInMcp(server: server, sessionId: session.id)
    }

    func returnFromTerminal() {
        model.returnFromTerminal(sessionId: session.id)
    }

    func openInTerminal() {
        model.openInTerminal(sessionId: session.id)
    }

    /// The crashed banner's Resume: the session's agent starts again on its conversation.
    func resumeCrashed() {
        model.resume(sessionId: session.id)
    }

    func openMcp() {
        model.open(.mcp, sessionId: session.id)
    }

    var bannerActions: SessionBannerActions {
        var actions = SessionBannerActions(openInTerminal: openInTerminal, signIn: signIn, openMcp: openMcp, resume: resumeCrashed)
        if model.canTurnOffMcp(session.agent) { actions.dontAskMcp = dontAskMcp }
        return actions
    }

    func dontAskMcp() {
        model.dontAskForMcp(sessionId: session.id)
    }

    func cancelHeld(_ id: UUID) {
        model.cancelHeld(id, sessionId: session.id)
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
        let banners = isEnded ? [] : model.notices(for: session.id)
        return VStack(spacing: Self.spacing) {
            // An ended session has no notices (its last state would mislead); the header says
            // Ended. The notices are always there, empty or not, so each one arrives and
            // leaves with its own motion, once.
            if !isEnded {
                // The clock ticks every second: only the notices read it.
                ObservationScope {
                    SessionBanners(
                        banners: banners, agent: session.agent, now: model.now, actions: bannerActions,
                        trailingGap: 0, onDismiss: dismissNotice)
                }
                .column()
                .region(.banners)
            }
            // Sized by the column, never measured for it (`FillLayout`).
            ConversationBody(model: model, session: session, store: store)
                .fillsProposal()
                .padding(.horizontal, -ConversationList.gutter)
                .artifactMentions(model.artifacts, sessionId: session.id, isLocal: host == nil)
                // On a narrow window the inspector shows over the conversation's list only:
                // never over the notices, a pending approval or the composer (SES2).
                .overlay(alignment: .topTrailing) { inspectorOverlay }
                .region(.conversation)
            if !isEnded, !model.signIn.cards(for: session.id).isEmpty {
                SignInCards(model: model.signIn, sessionId: session.id)
                    .column()
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text(verbatim: Self.signInLabel))
                    .region(.approval)
            }
            if !isEnded, model.pendingTerminalOpen == session.id {
                OpenInTerminalConfirmBar(onConfirm: model.confirmOpenInTerminal, onCancel: model.cancelOpenInTerminal)
                    .column()
            }
            // The rewind's bar sits under its message; here only while that message is not drawn.
            if !isEnded, let request = model.rewind, request.sessionId == session.id,
               store?.visibleRows.contains(where: { $0.id == request.itemId }) != true {
                RewindConfirmBar(request: request, onConfirm: model.confirmRewind, onCancel: model.cancelRewind)
                    .column()
            }
            if !model.sessionDecisions(for: session.id).isEmpty {
                InlineApprovals(model: model, sessionId: session.id)
                    .column()
                    .region(.approval)
                    .arrivesAsCard()
            }
            if let output = model.commandOutputs[session.id] {
                CommandOutputView(
                    output: output, actions: OutputActions(model: model, sessionId: session.id))
                    .column()
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text(verbatim: Self.commandOutputLabel))
                    .region(.approval)
            }
            // Typed while the Studio was out of reach (R26): they go, in order, once it is back.
            if !isEnded, !model.held(for: session.id).isEmpty {
                HeldSendsView(sends: model.held(for: session.id), onCancel: cancelHeld)
                    .column()
            }
            composer
                .column()
                .region(.composer)
        }
    }

    func dismissNotice(_ notice: SessionBanner) {
        model.dismissNotice(notice, sessionId: session.id)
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
            modeAppliesNextTurn: model.modeAppliesNextTurn(for: session),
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
            mentions: mentions,
            onKey: model.composerKey,
            caretAtEnd: caretAtEnd,
            draftKeeping: DraftKeeping(model: model, sessionId: session.id),
            onSend: model.sendComposer
        )
    }

    /// The caret of this session's composer is at the end of its draft.
    var caretAtEnd: () -> Bool {
        let (model, id) = (model, session.id)
        return { model.isComposerCaretAtEnd(in: id) }
    }

    /// The `@` picker's actions; the caret they report is also what the key router reads
    /// (↑/↓ at an edge, → at the end).
    var mentions: MentionActions {
        let (model, id) = (model, session.id)
        let base = MentionActions(model: model, sessionId: id)
        return MentionActions(
            picker: base.picker, isSearching: base.isSearching, mentions: base.mentions, caret: base.caret,
            caretMoved: { text, caret in
                model.noteComposerCaret(sessionId: id, text: text, caret: caret)
                base.caretMoved(text, caret)
            },
            key: base.key, accept: base.accept)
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
        return BypassConfirmation(
            confirm: model.confirmBypass, cancel: model.cancelBypass, isFocused: model.isBypassBarFocused)
    }

    /// This session's draft, bound to the session rather than to the selection: a late
    /// report from this editor never writes into another session's draft.
    var draft: Binding<String> {
        let (model, id) = (model, session.id)
        return Binding(get: { model.composerDraft(for: id) }, set: { model.typed($0, in: id) })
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

/// The session view's regions in VoiceOver's order (spec §8a.4, rule 7): the earlier a
/// region, the higher its sort priority.
enum SessionRegion: Int, CaseIterable {
    case header, banners, conversation, approval, composer

    var sortPriority: Double {
        Double(Self.allCases.count - rawValue)
    }
}

extension View {
    /// Places this view in VoiceOver's order through the session.
    func region(_ region: SessionRegion) -> some View {
        accessibilitySortPriority(region.sortPriority)
    }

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
    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.conversationBody)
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
                message: "The host can't read this agent's conversation."
            )
        }
    }

    func list(_ store: TimelineStore) -> ConversationList {
        ConversationList(
            rows: store.visibleRows,
            hasEarlier: store.hiddenCount > 0,
            follow: TailFollowInput(
                follower: store.follower,
                showsKeys: model.focus.current == .conversation(sessionId: session.id),
                onScroll: scrolled,
                onJumpToLatest: jumpedToLatest
            ),
            agentName: AgentBadge.style(for: session.agent).label,
            cursorId: model.activeTurnCursor,
            pending: model.pendingChips(for: session.id),
            localIds: Set(store.echoIds),
            pendingActions: PendingInputActions(takeBack: takeBack, sendAgain: sendAgain),
            attachments: model.sentAttachments,
            expansion: model.stripExpansion(for: store),
            onToggleStrip: toggleStrip,
            userRowActions: userRowActions,
            authors: model.messageAuthors(in: store),
            rewind: rewindBar,
            onShowEarlier: store.showEarlier
        )
    }

    /// A live session's user messages offer rewind and fork; an ended one's offer nothing.
    var userRowActions: UserRowActions? {
        guard model.selectedSession?.id == session.id else { return nil }
        return UserRowActions(rewindFiles: rewindFiles, fork: fork, rewindConversation: rewindConversation)
    }

    /// This session's rewind question, drawn under its message.
    var rewindBar: RewindBar? {
        guard let request = model.rewind, request.sessionId == session.id else { return nil }
        return RewindBar(request: request, confirm: model.confirmRewind, cancel: model.cancelRewind)
    }

    func rewindFiles(_ itemId: String) {
        model.rewindFiles(to: itemId, sessionId: session.id)
    }

    func fork(_ itemId: String) {
        model.fork(from: itemId, sessionId: session.id)
    }

    func rewindConversation(_ itemId: String) {
        model.rewindConversation(to: itemId, sessionId: session.id)
    }

    func toggleStrip(_ stripId: String) {
        model.toggleToolStrip(stripId, in: session.id)
    }

    /// The list reports for its own session (it may still report as it goes away).
    func scrolled(distanceFromBottom: CGFloat, byUser: Bool) {
        model.conversationScrolled(distanceFromBottom: distanceFromBottom, byUser: byUser, in: session.id)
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
