import MCProtocol
import SwiftUI

/// The right column: the project's notes, its suggestions (only when it has any), its goals
/// board (from a host that serves one), the supervisor's ideas, then the thread, with the
/// composer below. Until the supervisor is set up it explains where to do that instead. It is never
/// narrower than `CardTextLayout.minColumnWidth`, the width the cards' text is measured at.
struct ProjectSupervisorColumn: View {
    let model: AppModel
    let page: ProjectPageStore

    var body: some View {
        content.frame(minWidth: CardTextLayout.minColumnWidth)
    }

    @ViewBuilder private var content: some View {
        if page.isNotConfigured {
            SupervisorNotConfigured()
        } else {
            VStack(spacing: Metrics.md) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Metrics.lg) {
                            ProjectNotes(model: model, page: page)
                            if let feed = model.projectFeed {
                                SuggestionsFeed(model: model, store: feed, showsWhenEmpty: false)
                            }
                            if model.hostServesAssistant {
                                BoardView(model: model, projectPath: page.projectPath)
                            }
                            ideasSection
                            ProjectThreadView(model: model, page: page)
                        }
                        .padding(.horizontal, Metrics.xxs)
                    }
                    .scrollIndicators(.never)
                    .defaultScrollAnchor(.bottom)
                    .coordinateSpace(.named(Self.scrollSpace))
                    .onGeometryChange(for: CGFloat.self, of: \.size.height, action: viewportChanged)
                    .onChange(of: page.scrollToken, initial: true) { scrollToRevealed(proxy) }
                }
                ThreadComposer(model: model, page: page)
            }
        }
    }

    /// The column's scroll view, which the shown card measures itself against.
    nonisolated static let scrollSpace = "ideasScroll"

    func viewportChanged(_ height: CGFloat) {
        page.ideasViewportHeight = height
    }

    /// The idea "Open Idea" showed, in the middle of the column (`ProjectPageStore.scrollToken`).
    func scrollToRevealed(_ proxy: ScrollViewProxy) {
        guard let id = page.revealedIdeaId else { return }
        proxy.scrollTo(id, anchor: .center)
    }

    private var ideasSection: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.sm) {
                SectionLabel(title: "Ideas")
                if page.busy {
                    ProgressView().controlSize(.small)
                }
                if let status = Self.status(page) {
                    Text(verbatim: status)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, Metrics.xs)
            if page.ideas.isEmpty {
                Text(verbatim: Self.noIdeas(page))
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(Metrics.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            }
            ForEach(page.ideas) { idea in
                IdeaCard(model: model, idea: idea, isDiscussing: idea.id == page.discussingIdeaId)
                    .id(idea.id)
                    .onGeometryChange(for: CGRect.self, of: Self.frameInColumn) { cardMoved(idea.id, to: $0) }
            }
        }
    }

    nonisolated static func frameInColumn(_ proxy: GeometryProxy) -> CGRect {
        proxy.frame(in: .named(scrollSpace))
    }

    /// Only the shown idea's card is followed (`ProjectPageStore.revealedCardIsInView`).
    func cardMoved(_ id: UUID, to frame: CGRect) {
        if id == page.revealedIdeaId {
            page.revealedCardMeasured(frame)
        }
    }

    /// Beside the Ideas label: the supervisor at work, or why its last run failed.
    static func status(_ page: ProjectPageStore) -> String? {
        if page.busy {
            return "Supervisor is working…"
        }
        return page.runFailure.map { "Last run failed: \($0)" }
    }

    static func noIdeas(_ page: ProjectPageStore) -> String {
        if !page.hasLoaded {
            return "Loading the supervisor’s ideas…"
        }
        return page.busy
            ? "The supervisor is thinking about this project…"
            : "No ideas yet. Ask for ideas and the supervisor reads the project and suggests a few."
    }
}

/// Shown instead of ideas and thread until the supervisor has its key.
struct SupervisorNotConfigured: View {
    var body: some View {
        VStack(spacing: Metrics.md) {
            Image(systemName: "sparkles")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 68, height: 68)
                .background(Palette.neutralSoft, in: Circle())
                .overlay(Circle().strokeBorder(Palette.stroke, lineWidth: 1))
            Text("The supervisor isn’t set up")
                .font(Typography.headline)
                .foregroundStyle(Palette.textPrimary)
            Text("Once it is, it summarises this project, suggests ideas and discusses them with you. It only ever proposes: you start every session.")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            SettingsLink {
                PillLabel(title: "Set up in Settings", symbol: "gearshape", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous))
    }
}

/// One idea: kind and business-logic badges, title, rationale, the prompt a start sends,
/// and Start session / Discuss / Dismiss. Start session (`s`) opens the permission picker
/// in place of the buttons; picking a mode starts the session. A long prompt must be opened
/// ("Show all") before Start, its picker or its keys do anything.
struct IdeaCard: View {
    let model: AppModel
    let idea: IdeaCardModel
    let isDiscussing: Bool
    /// The prompt the user opened with "Show all"; it counts only while it is this prompt.
    @State private var openedText: String?

    private var gate: FullTextGate {
        Self.gate(idea, openedText: openedText)
    }

    /// The gate on `startPrompt`, which is what a start sends.
    static func gate(_ idea: IdeaCardModel, openedText: String?) -> FullTextGate {
        FullTextGate.opened(idea.startPrompt, openedText: openedText, intact: idea.startPromptIntact)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: idea.kind.label, tone: .neutral, symbol: idea.kind.symbol)
                if idea.businessLogic {
                    Chip(text: "Business logic", tone: .accent, symbol: "briefcase")
                        .help("The supervisor thinks this needs a business decision from you")
                }
                if let status = Self.statusChip(idea.status) {
                    Chip(text: status.text, tone: status.tone, symbol: status.symbol)
                }
            }
            Text(verbatim: idea.title)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            ProjectMarkdown(text: idea.rationale, font: Typography.secondary, color: Palette.textSecondary, lineLimit: rationaleLines)
            ExpandableText(gate: gate, help: "The prompt a new session would start with", expand: expand)
            actions
        }
        .padding(Metrics.lg)
        .flatLayer(shape, stroke: isDiscussing || isRevealed ? Palette.accent.opacity(0.45) : Palette.stroke)
        .modifier(StartKeys(
            model: model, target: target, approvedPrompt: gate.approvedText,
            keyboardToken: keyboardToken, keyboardRequested: keyboardRequested, keyboardChanged: keyboardChanged))
    }

    private var target: StartTarget { .idea(idea.id) }

    /// The rationale's lines until it is cut.
    static let collapsedRationaleLines = 6

    /// "Open Idea" showed this idea: it stands out, its rationale whole.
    var isRevealed: Bool {
        model.projectPage?.revealedIdeaId == idea.id
    }

    var rationaleLines: Int? {
        isRevealed ? nil : Self.collapsedRationaleLines
    }

    func keyboardChanged(_ has: Bool) {
        model.projectPage?.ideaKeyboardChanged(idea.id, has: has)
    }

    /// The page's one-shot keyboard request, when it is for this card.
    var keyboardToken: Int? {
        model.projectPage?.keyboardRequest.flatMap { $0.ideaId == idea.id ? $0.token : nil }
    }

    func keyboardRequested(_ token: Int) {
        model.projectPage?.consumeKeyboardRequest(KeyboardRequest(ideaId: idea.id, token: token))
    }

    @ViewBuilder private var actions: some View {
        if model.projectPage?.startPicker == target, let approved = gate.approvedText {
            StartSessionPicker(model: model, target: target, approvedPrompt: approved)
        } else {
            buttons
        }
    }

    private var buttons: some View {
        HStack(spacing: Metrics.sm) {
            StartSessionButton(
                model: model, target: target,
                help: "Pick permissions and start a session in this project with this prompt now",
                canStart: gate.allowsAction)
            Button(action: discuss) {
                PillLabel(title: "Discuss", symbol: "bubble.left", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            Spacer(minLength: Metrics.sm)
            Button(action: dismiss) {
                Text("Dismiss")
            }
            .buttonStyle(PillStyle(kind: .quiet))
        }
        .disabled(!model.canDecide)
    }

    static func statusChip(_ status: SupervisorIdea.Status) -> (text: String, tone: ChipTone, symbol: String?)? {
        switch status {
        // Nothing in Octopod snoozes an idea: a snoozed one (from another host) shows as new.
        case .new, .dismissed, .snoozed: nil
        case .accepted: ("Accepted", .success, "checkmark")
        case .discussing: ("Discussing", .accent, "bubble.left")
        }
    }

    func discuss() {
        model.discussIdea(idea.id)
    }

    func dismiss() {
        model.dismissIdea(idea.id)
    }

    func expand() {
        openedText = idea.startPrompt
    }
}
