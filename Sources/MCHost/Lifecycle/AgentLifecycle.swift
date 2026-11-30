import Foundation
import MCProtocol

/// How often and how long the host waits in lifecycle work.
public struct LifecycleTiming: Sendable, Equatable {
    /// Between two inventory probes (version, sign-in, updates) and login-error scans.
    public var inventoryInterval: TimeInterval
    /// Between two looks at a pane whose agent was asked to exit.
    public var exitPoll: Duration
    /// Looks before the agent is replaced anyway.
    public var exitPolls: Int
    /// Between two looks at Claude's sign-in window.
    public var loginPoll: Duration
    /// Looks before Claude's sign-in is given up (16 minutes at the standard poll).
    public var loginPolls: Int
    /// How long the TUI gets to redraw after a key (effort slider).
    public var settle: Duration

    public init(
        inventoryInterval: TimeInterval, exitPoll: Duration, exitPolls: Int, loginPoll: Duration, loginPolls: Int,
        settle: Duration
    ) {
        self.inventoryInterval = inventoryInterval
        self.exitPoll = exitPoll
        self.exitPolls = exitPolls
        self.loginPoll = loginPoll
        self.loginPolls = loginPolls
        self.settle = settle
    }

    public static let standard = LifecycleTiming(
        inventoryInterval: 180, exitPoll: .milliseconds(250), exitPolls: 40, loginPoll: .seconds(1), loginPolls: 960,
        settle: .milliseconds(300))
}

/// The parts of the host that manage agents rather than sessions: the inventory, the
/// sign-ins, saved conversations and updates. `HostEngine` runs without them
/// (tests, and hosts that do not manage agents): lifecycle requests are then refused.
public struct AgentLifecycle: Sendable {
    let inventory: AgentInventory
    let login: LoginCoordinator
    let conversations: ConversationIndex
    /// Runs `codex update`, which may take minutes.
    let updateRunner: any ProcessRunning
    let home: String
    let timing: LifecycleTiming
    let sleep: @Sendable (Duration) async throws -> Void

    init(
        inventory: AgentInventory, login: LoginCoordinator, conversations: ConversationIndex,
        updateRunner: any ProcessRunning, home: String, timing: LifecycleTiming = .standard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.inventory = inventory
        self.login = login
        self.conversations = conversations
        self.updateRunner = updateRunner
        self.home = home
        self.timing = timing
        self.sleep = sleep
    }

    /// The app's wiring: probes through `runner` (bounded per call), updates through
    /// `updateRunner`. Claude's sign-in window is the engine's (`openSignInTerminal(_:)`).
    /// The config's executables (`claudePath`, and `codexPath` when it names one) are the
    /// only ones probed for their agent; well-known folders and the login shell's `PATH` are
    /// searched only for an agent the config names none for, as a launch does. So the
    /// inventory asks the agents the sessions run.
    public static func standard(
        runner: any ProcessRunning, updateRunner: any ProcessRunning, claudePath: String, codexPath: String? = nil,
        home: String, searchPath: @escaping @Sendable () async -> String?
    ) -> AgentLifecycle {
        var configured: [AgentKind: String] = [.claude: claudePath]
        configured[.codex] = codexPath
        return AgentLifecycle(
            inventory: AgentInventory(
                runner: runner, environment: .init(home: home, searchPath: searchPath), configured: configured),
            login: LoginCoordinator(),
            conversations: ConversationIndex(home: home),
            updateRunner: updateRunner,
            home: home
        )
    }
}

/// The engine's in-memory lifecycle state.
struct LifecycleRuntime {
    /// Sessions whose agent reported that its sign-in ended.
    var needsLogin: Set<String> = []
    /// Sessions being restarted, resumed or switched.
    var busy: Set<String> = []
    var updating: Set<AgentKind> = []
    /// Bumped by every sign-in start, cancel and end: a watcher of an older one stops.
    var loginGenerations: [AgentKind: Int] = [:]
    var lastProbe: Date?
    var probing = false
    /// What clients last heard, so only changes are sent and new clients catch up.
    var inventory: [AgentStatus] = []
    var sessions: [String: SessionLifecycleState] = [:]
}
