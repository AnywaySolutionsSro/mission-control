import Foundation
import MCProtocol
import Observation

/// What the supervisor panel can be about: the item or area on screen.
public enum SupervisorContextTarget: Hashable, Sendable {
    case inbox
    case decision(UUID)
    case sessions
    case session(String)
    case decided
    case dashboard
    case project(String)
    /// Home, the landing page, with the panel docked beside it.
    case home
    /// The Supervisor page: its goals board, with the thread docked beside it.
    case supervisor
    /// The Supervisor page's Memory tab: the notes it lists.
    case memory
}

/// A one-tap question above the panel's composer, chosen by what the panel is about.
public struct SupervisorQuickAction: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let symbol: String
    /// What is sent, as if typed.
    public let prompt: String

    static let secondOpinion = SupervisorQuickAction(
        id: "second-opinion", title: "Second opinion: is this safe to approve?", symbol: "checkmark.shield",
        prompt: "Second opinion: is this safe to approve? What could go wrong?")
    static let sessionDoing = SupervisorQuickAction(
        id: "session-doing", title: "What is this session doing / stuck on?", symbol: "questionmark.circle",
        prompt: "What is this session doing, and is it stuck on anything?")
    static let sessionProgress = SupervisorQuickAction(
        id: "session-progress", title: "Summarise progress", symbol: "list.bullet",
        prompt: "Summarise this session's progress so far.")
    static let decidedToday = SupervisorQuickAction(
        id: "decided-today", title: "Summarise today's decisions", symbol: "checkmark.seal",
        prompt: "Summarise today's decisions. Is there anything I should look at again?")
    static let projectIdeas = SupervisorQuickAction(
        id: "project-ideas", title: "Ideas for this project", symbol: "lightbulb",
        prompt: "What ideas do you have for this project?")
    static let homeFirst = SupervisorQuickAction(
        id: "home-first", title: "What needs me first?", symbol: "list.number",
        prompt: "Looking at everything on Home, what needs me first, and why?")
    static let dashboardWorry = SupervisorQuickAction(
        id: "dashboard-worry", title: "Anything worrying?", symbol: "exclamationmark.triangle",
        prompt: "Is there anything worrying in these numbers?")
}

/// One message of the global thread, sanitized once for display.
public struct SupervisorBubbleModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let role: ThreadMessage.Role
    public let body: String
    public let at: Date
    /// What the user was looking at when they sent it.
    public let contextLabel: String?
    /// Leftovers the supervisor proposes to remove, for the user to confirm.
    public let cleanup: CleanupProposalModel?
    /// A session control, request review or hook test it proposes (the panel's v2 cards).
    public let actions: ActionProposals
    /// The supervisor's proposal, as sent: the assistant's cards are drawn from it and its record.
    public let action: ThreadAction?

    init(_ message: ThreadMessage) {
        let action = message.role == .supervisor ? message.action : nil
        self.action = action
        cleanup = action.flatMap(CleanupProposalModel.init)
        actions = ActionProposals(action, projectPath: message.projectPath, started: message.started != nil)
        id = message.id
        role = message.role
        body = SupervisorText.multiline(message.body, maxLength: SupervisorText.Limits.message)
        at = message.at
        contextLabel = message.contextLabel
            .map { SupervisorText.line($0, maxLength: SupervisorText.Limits.reason) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Whether the panel was open, kept in `UserDefaults` across launches.
public struct SupervisorPanelMemory: @unchecked Sendable {
    static let openKey = "MissionControl.supervisorPanelOpen"

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var isOpen: Bool {
        defaults.bool(forKey: Self.openKey)
    }

    public func save(isOpen: Bool) {
        defaults.set(isOpen, forKey: Self.openKey)
    }
}

/// The supervisor panel available in every area: open or not, the global thread (sanitized
/// as it arrives; any project's messages are ignored), the draft, and what the next message
/// is about.
@MainActor
@Observable
public final class SupervisorPanelStore {
    public enum ContextMode: Hashable, Sendable {
        /// The message is about whatever is on screen when it is sent.
        case following
        /// The user removed the context: messages go without one.
        case removed
        /// The user pinned this item: messages stay about it wherever they go.
        case pinned(SupervisorContextTarget)
    }

    static let threadLimit = 200

    public internal(set) var isOpen = false
    /// The panel's editor has (or is asked to take) the keyboard; the window's root then
    /// steps aside (`AppModel.rootTakesKeyboard`).
    public var isFocused = false
    public private(set) var hasLoaded = false
    /// Oldest first.
    public private(set) var thread: [SupervisorBubbleModel] = []
    /// A message was sent and no answer (or error) has come back yet.
    public internal(set) var isAwaitingReply = false
    public var draft = ""
    public internal(set) var contextMode: ContextMode = .following
    /// The "Doctor" switch: messages ask about the agents' setup and run as the host's doctor
    /// run (`SupervisorContext.Area.doctor`) instead of carrying what is on screen.
    public internal(set) var isDoctor = false
    /// Home's window is wide enough for the docked panel (Home reports it as it lays out).
    public internal(set) var dockFits = true
    /// Where the keyboard was before a question asked from the palette put it in this
    /// composer: Escape there gives it back (`cancelSupervisorComposer`).
    public internal(set) var askedFrom: FocusReturn?
    /// The hook tests this client sent (`runHookTest`) and the host has neither marked as run
    /// nor refused: their cards wait and do not send again. An error answering one clears it.
    public internal(set) var hookTestsRunning: Set<UUID> = []
    /// What the host says became of each config change it was asked about (by message id).
    public internal(set) var configChanges: [UUID: ConfigChangeState] = [:]
    /// This client asked the host for the thread (`openSupervisor`) and has not closed it.
    @ObservationIgnored var isSubscribed = false
    @ObservationIgnored var memory: SupervisorPanelMemory?

    init() {}

    // MARK: Reducers

    func apply(_ messages: [ThreadMessage]) {
        hasLoaded = true
        thread = Array(messages.filter(\.isGlobal).map(SupervisorBubbleModel.init).suffix(Self.threadLimit))
        if thread.last?.role == .supervisor {
            isAwaitingReply = false
        }
    }

    func apply(_ message: ThreadMessage) {
        guard message.isGlobal else { return }
        let bubble = SupervisorBubbleModel(message)
        // A message the host sends again (a hook test it marked as run) keeps its place.
        if let index = thread.firstIndex(where: { $0.id == message.id }) {
            thread[index] = bubble
        } else {
            thread = Array((thread + [bubble]).suffix(Self.threadLimit))
        }
        if message.role == .supervisor {
            isAwaitingReply = false
        }
    }

    /// The host refused hook test `id`: its card can run again.
    func noteHookTestFailed(_ id: UUID) {
        hookTestsRunning.remove(id)
    }

    /// An older host's error names no request: every waiting hook test can run again.
    func noteHookTestsFailed() {
        hookTestsRunning = []
    }

    /// Any error ends the wait: the host refused, or the run failed.
    func noteError() {
        isAwaitingReply = false
    }

    /// The trimmed draft, clearing it; nil when there is nothing to send.
    func takeDraft() -> String? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        draft = ""
        return text
    }

    func setOpen(_ open: Bool) {
        isOpen = open
        memory?.save(isOpen: open)
    }
}
