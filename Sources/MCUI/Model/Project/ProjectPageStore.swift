import Foundation
import MCProtocol
import Observation

/// The supervisor's state for one open project page, sanitized as it arrives. Messages for
/// any other project are ignored.
@MainActor
@Observable
public final class ProjectPageStore {
    /// The thread keeps at most this many messages (the host sends the latest 200).
    static let threadLimit = 200
    /// Ideas kept on the page.
    static let ideaLimit = 50

    public let projectPath: String
    /// Sanitized, for display.
    public let name: String
    public let displayPath: String

    /// False until the host sent the project's supervisor state.
    public private(set) var hasLoaded = false
    public private(set) var summary: SummaryCardModel?
    /// Newest first, never dismissed ones.
    public private(set) var ideas: [IdeaCardModel] = []
    /// Oldest first.
    public private(set) var thread: [ThreadBubbleModel] = []
    public private(set) var busy = false
    /// Why this project's last supervisor run failed (sanitized), until the next run starts.
    public private(set) var runFailure: String?
    public private(set) var budget: BudgetPillModel?
    /// The notes the user saved for the project, oldest first, as the host last sent them.
    /// One that is empty once cleaned is not listed, but still counts (`noteCount`).
    public private(set) var notes: [ProjectNoteModel] = []
    /// How many notes the host sent for the project (at most 20): what its limit counts.
    public private(set) var noteCount = 0
    /// Notes sent from this page (`ProjectNoteModel.key`) and not yet answered: the host's
    /// next state, or its error for `addSupervisorNote`, clears them.
    public private(set) var savingNotes: Set<String> = []

    /// The thread composer's text.
    public var draft = ""
    /// The idea the next message is about ("Discuss"), if any.
    public internal(set) var discussingIdeaId: UUID?
    /// Ideas dismissed here and not yet confirmed by the host, with whether each was under
    /// discussion: hidden even while the host still lists them (Undo window, sending).
    @ObservationIgnored private(set) var dismissing: [UUID: (card: IdeaCardModel, discussing: Bool)] = [:]
    /// Bumped to move the keyboard into the thread composer.
    public internal(set) var composerFocusToken = 0
    /// The card whose permission picker is open, if any (one at a time).
    public private(set) var startPicker: StartTarget?
    /// The name the open picker starts its session with (W4-NAME): the idea's title,
    /// editable; empty starts it unnamed.
    public var startName = ""
    /// What was started from this page while it was open.
    public private(set) var started: Set<StartTarget> = []

    /// The idea the feed's "Open Idea" showed: its card stands out, its rationale whole, until
    /// another card takes the keyboard or a discussion starts (`ProjectPageStore+Reveal`).
    public internal(set) var revealedIdeaId: UUID? {
        didSet {
            if revealedIdeaId != oldValue {
                revealedCardFrame = nil
            }
        }
    }
    /// Bumped each time an idea is shown (the keyboard request's token).
    public internal(set) var revealToken = 0
    /// Bumped to scroll the shown card into view: when it is shown, and again (a few times at
    /// most) when its first measures find it outside the column, as layout settles.
    public internal(set) var scrollToken = 0
    @ObservationIgnored var scrollRetries = 0
    /// A one-shot request for a card to take the keyboard: the card consumes it as it acts on
    /// it, so a card drawn again later never takes the keyboard by itself.
    public internal(set) var keyboardRequest: KeyboardRequest?
    /// The shown idea's card has held the keyboard since it was shown: another card taking it
    /// after that is the user moving on.
    @ObservationIgnored var revealedCardHadKeyboard = false
    /// The idea whose card holds the keyboard, as its view reports it.
    public internal(set) var ideaWithKeyboard: UUID?
    /// Where the shown idea's card sits in the column's visible area, and that area's height,
    /// as the views last measured them (`revealedCardIsInView`).
    @ObservationIgnored var revealedCardFrame: CGRect?
    @ObservationIgnored var ideasViewportHeight: CGFloat = 0
    /// An idea asked for before the page's ideas arrived, and when the wait for them ends.
    @ObservationIgnored var pendingReveal: (id: UUID, deadline: Date)?
    /// Told, once, why an asked-for idea could not be shown (the window's toast).
    @ObservationIgnored var onRevealFailed: (@MainActor (String) -> Void)?
    /// Something else holds the keyboard now (a text input, a list on the page): an idea
    /// shown later than the click then leaves it there.
    @ObservationIgnored var keyboardIsTaken: (@MainActor () -> Bool)?

    init(projectPath: String, name: String, budget: SupervisorBudget?) {
        self.projectPath = projectPath
        self.name = name
        displayPath = CardText.plain(projectPath, maxLength: AppModel.Limits.path)
        self.budget = budget.map(BudgetPillModel.init)
    }

    /// The idea being discussed, while it is still on the page.
    public var discussingIdea: IdeaCardModel? {
        ideas.first { $0.id == discussingIdeaId }
    }

    /// On-demand work is allowed unless the budget says otherwise (unknown counts as allowed:
    /// the host refuses what it cannot afford).
    public var allowsWork: Bool {
        budget?.allowsWork ?? true
    }

    public var isNotConfigured: Bool {
        budget?.state == .notConfigured
    }

    func idea(_ id: UUID?) -> IdeaCardModel? {
        ideas.first { $0.id == id }
    }

    /// The session the host recorded as started from the target, if any.
    func hostStart(_ target: StartTarget) -> ProposalStart? {
        switch target {
        case .idea(let id): idea(id)?.started
        case .message(let id): thread.first { $0.id == id }?.started
        }
    }

    /// The prompt a target starts with and the idea it carries out; nil when it is gone or
    /// was already started, here or anywhere (the host's record, W4-FIX): never twice.
    func startRequest(_ target: StartTarget) -> (prompt: String, ideaId: UUID?)? {
        guard !started.contains(target), hostStart(target) == nil else { return nil }
        switch target {
        case .idea(let id):
            return idea(id).map { ($0.startPrompt, $0.id) }
        case .message(let id):
            return thread.first { $0.id == id }?.proposal.map { ($0.prompt, $0.ideaId) }
        }
    }

    func logoProposal(_ messageId: UUID) -> LogoProposalModel? {
        thread.first { $0.id == messageId }?.logoProposal
    }

    func replyProposal(_ messageId: UUID) -> ReplyProposalModel? {
        thread.first { $0.id == messageId }?.replyProposal
    }

    // MARK: Reducers

    func apply(_ state: ProjectSupervisorState) {
        guard state.projectPath == projectPath else { return }
        hasLoaded = true
        summary = state.summary.flatMap { $0.projectPath == projectPath ? SummaryCardModel($0) : nil }
        let listed = state.ideas.filter { $0.projectPath == projectPath }
        confirmDismissals(listed)
        ideas = visible(listed.map(IdeaCardModel.init))
        thread = Array(state.thread.filter { $0.projectPath == projectPath }.map(ThreadBubbleModel.init).suffix(Self.threadLimit))
        busy = state.busy
        let stored = state.notes.filter { $0.projectPath == projectPath }.prefix(SupervisorNoteLimits.maxNotes)
        noteCount = stored.count
        notes = stored.compactMap(ProjectNoteModel.init)
        savingNotes = []
        if busy {
            runFailure = nil
        }
        settleReveal()
    }

    /// A current host's error for a supervisor run of this project (its subject names the
    /// project's path). Another project's is ignored.
    func noteRunFailure(path: String, _ message: String) {
        guard path == projectPath else { return }
        runFailure = CardText.plain(message, maxLength: AppModel.Limits.toast)
    }

    /// A note this page just sent: blocked until the host answers.
    func markSaving(_ text: String) {
        savingNotes.insert(ProjectNoteModel.key(text))
    }

    /// The host refused a note for this project (`addSupervisorNote`'s error): it may be sent again.
    func noteSaveFailed(path: String?) {
        guard path == nil || path == projectPath else { return }
        savingNotes = []
    }

    func apply(_ idea: SupervisorIdea) {
        guard idea.projectPath == projectPath else { return }
        confirmDismissals([idea])
        let card = IdeaCardModel(idea)
        ideas = visible(ideas.filter { $0.id != idea.id } + [card])
        settleReveal()
    }

    func apply(_ message: ThreadMessage) {
        guard message.projectPath == projectPath else { return }
        thread = Array((thread.filter { $0.id != message.id } + [ThreadBubbleModel(message)]).suffix(Self.threadLimit))
    }

    func apply(_ newSummary: ProjectSummary) {
        guard newSummary.projectPath == projectPath else { return }
        summary = SummaryCardModel(newSummary)
    }

    func apply(_ newBudget: SupervisorBudget) {
        budget = BudgetPillModel(newBudget)
    }

    /// Hides a dismissed idea at once, and keeps it hidden from the host's updates until
    /// they mark it dismissed too.
    func removeIdea(_ id: UUID) {
        guard let card = idea(id) else { return }
        dismissing[id] = (card, discussingIdeaId == id)
        ideas.removeAll { $0.id == id }
        if discussingIdeaId == id {
            discussingIdeaId = nil
        }
    }

    /// Puts back an idea whose dismissal was undone or could not be sent, with its
    /// discussion if it had one.
    func restoreIdea(_ id: UUID) {
        guard let (card, discussing) = dismissing.removeValue(forKey: id) else { return }
        ideas = visible(ideas.filter { $0.id != id } + [card])
        if discussing {
            discussingIdeaId = id
        }
    }

    /// The host lists these ideas as dismissed: nothing is left to hold back for them.
    private func confirmDismissals(_ listed: [SupervisorIdea]) {
        for idea in listed where idea.status == .dismissed {
            dismissing.removeValue(forKey: idea.id)
        }
    }

    func openStartPicker(_ target: StartTarget) {
        startPicker = target
        startName = suggestedName(target)
    }

    /// The title of the idea the target carries out, cut to a session name's length; empty
    /// when it names none on the page.
    func suggestedName(_ target: StartTarget) -> String {
        let ideaId: UUID? = switch target {
        case .idea(let id): id
        case .message(let id): thread.first { $0.id == id }?.proposal?.ideaId
        }
        return String((idea(ideaId)?.title ?? "").prefix(SessionTitle.maxLength))
    }

    func closeStartPicker() {
        startPicker = nil
        startName = ""
    }

    /// A send the host refused: the card can be used again (the host's own mark, if any, stays).
    func unmarkStarted(_ target: StartTarget) {
        started.remove(target)
    }

    func markStarted(_ target: StartTarget) {
        started.insert(target)
        closeStartPicker()
    }

    func discuss(_ id: UUID) {
        discussingIdeaId = id
        revealedIdeaId = nil
        composerFocusToken += 1
    }

    func stopDiscussing() {
        discussingIdeaId = nil
    }

    func focusComposer() {
        composerFocusToken += 1
    }

    /// The trimmed draft and the idea it is about, clearing both; nil when there is nothing to send.
    func takeMessage() -> (text: String, ideaId: UUID?)? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let ideaId = discussingIdea?.id
        draft = ""
        discussingIdeaId = nil
        return (text, ideaId)
    }

    /// Newest first, without dismissed ideas or those dismissed here and not yet confirmed.
    private func visible(_ cards: [IdeaCardModel]) -> [IdeaCardModel] {
        Array(cards.filter { $0.status != .dismissed && dismissing[$0.id] == nil }.sorted(by: IdeaCardModel.newestFirst).prefix(Self.ideaLimit))
    }
}
