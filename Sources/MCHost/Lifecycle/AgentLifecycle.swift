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
    /// Between two looks at a sign-in window.
    public var loginPoll: Duration
    /// Looks before a sign-in is given up (16 minutes at the standard poll: a Codex
    /// device code lives 15).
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

/// What `startSession` passes to the Codex launcher.
public struct CodexLaunchRequest: Sendable, Equatable {
    public let codexPath: String
    public let hookBinary: URL
    public let projectPath: String
    public let mode: PermissionMode
}

/// The parts of the host that manage agents rather than sessions: the inventory, the
/// sign-in window, saved conversations and updates. `HostEngine` runs without them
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
    /// The Codex launch command line for a session, without its prompt (C2's
    /// `CodexCommand.arguments`); nil while this host cannot start Codex sessions.
    let codexLaunch: @Sendable (CodexLaunchRequest) throws -> [String]?

    init(
        inventory: AgentInventory, login: LoginCoordinator, conversations: ConversationIndex,
        updateRunner: any ProcessRunning, home: String, timing: LifecycleTiming = .standard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        codexLaunch: @escaping @Sendable (CodexLaunchRequest) throws -> [String]? = { _ in nil }
    ) {
        self.inventory = inventory
        self.login = login
        self.conversations = conversations
        self.updateRunner = updateRunner
        self.home = home
        self.timing = timing
        self.sleep = sleep
        self.codexLaunch = codexLaunch
    }

    /// The app's wiring: probes through `runner` (bounded per call), sign-in windows on
    /// the private `LoginCoordinator.server`, updates through `updateRunner`.
    public static func standard(
        runner: any ProcessRunning, updateRunner: any ProcessRunning, tmuxPath: String, claudePath: String,
        home: String, searchPath: @escaping @Sendable () async -> String?
    ) -> AgentLifecycle {
        let tmux = TmuxController(runner: runner, tmux: URL(fileURLWithPath: tmuxPath), server: LoginCoordinator.server)
        return AgentLifecycle(
            inventory: AgentInventory(
                runner: runner, environment: .init(home: home, searchPath: searchPath), configured: [.claude: claudePath]),
            login: LoginCoordinator(tmux: tmux),
            conversations: ConversationIndex(home: home),
            updateRunner: updateRunner,
            home: home,
            codexLaunch: codexLaunch
        )
    }

    /// The Codex launch command line without a prompt: the one a new session starts with
    /// (`CodexCommand.arguments`), so a restart or resume repeats its sandbox, approvals
    /// and hooks exactly.
    @Sendable static func codexLaunch(_ request: CodexLaunchRequest) throws -> [String]? {
        try CodexCommand.arguments(
            codexPath: request.codexPath, hookBinary: request.hookBinary, projectPath: request.projectPath,
            mode: request.mode, prompt: nil)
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
