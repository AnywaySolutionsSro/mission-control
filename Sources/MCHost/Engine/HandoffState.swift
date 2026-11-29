import Foundation
import MCProtocol

/// What the engine keeps about terminal hand-offs. Nothing here says whether a session is
/// in a terminal: the store's `drive` and tmux do.
struct HandoffState {
    /// What is being done to a session's terminal.
    enum Flight: Equatable {
        /// Moving the conversation into a terminal, or back.
        case open, comeBack
        /// The tick closing a window that is not the session's terminal.
        case tidy

        /// The drive a session has once the flight is over; a tidy changes none.
        var target: SessionDrive? {
            switch self {
            case .open: .terminal
            case .comeBack: .structured
            case .tidy: nil
            }
        }
    }

    /// Hand-offs under way, by session. While a session has one, no agent is started for
    /// it and no second hand-off begins.
    var flights: [String: Flight] = [:]
    /// The agent an open is stopping, by session: the launch it came from
    /// (`SessionRegistry.generation`), and whether that launch's `exited` was handled since.
    var exitWatch: [String: (generation: Int, seen: Bool)] = [:]
    /// Sign-in windows being opened, by agent: a second caller waits for the first.
    var signIns: [AgentKind: Task<Result<String, HandoffRefusal>, Never>] = [:]
    /// The processes each terminal window ran when it opened (`TerminalHandoff.processes`).
    /// The store keeps them too (`Store.terminalProcesses`): after a restart they are read
    /// from there (`HostEngine.terminalProcesses(of:)`).
    var processes: [String: [ProcessIdentity]] = [:]
}

/// Why the engine did not hand a session over, as the user is told.
struct HandoffRefusal: Error, Equatable {
    let reason: String

    static let working = HandoffRefusal(reason: "the session is working")
    static let busy = HandoffRefusal(reason: "another hand-off of this session is under way")
    static let unknownSession = HandoffRefusal(reason: HostErrorText.unknownSession)
    static let store = HandoffRefusal(reason: HostErrorText.storeFailure)
    static let launch = HandoffRefusal(reason: "the session's launch record could not be read")
    static let notDriven = HandoffRefusal(reason: "this session is not driven by Octopod")
    static let noConversation = HandoffRefusal(reason: "the session has no conversation yet; send a message first")
    static let agentMissing = HandoffRefusal(reason: "the agent is not installed")
    static let stillDriven = HandoffRefusal(reason: "the agent is still running")
    static let notStopped = HandoffRefusal(reason: "the agent was not seen to stop")
    static let alreadyOpen = HandoffRefusal(reason: "a terminal is already open for this session")
    static let ended = HandoffRefusal(reason: "the session ended")
    static let terminal = HandoffRefusal(reason: "the terminal did not answer")
    static let stillRunning = HandoffRefusal(reason: "the terminal's agent is still running")

    /// Fixed words for each failure; tmux's own text is never shown.
    init(_ failure: HandoffFailure) {
        self = switch failure {
        case .stillDriven: .stillDriven
        case .alreadyOpen: .alreadyOpen
        case .noConversation: .noConversation
        case .agentMissing: .agentMissing
        case .tmux(TerminalHandoff.stillRunningCode): .stillRunning
        case .tmux: .terminal
        }
    }

    init(reason: String) {
        self.reason = reason
    }
}
