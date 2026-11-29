import Darwin
import Foundation
import MCProtocol

/// How the engine reaches agents that outlive it: each runs under its session's broker
/// (`octopod-agentd`, spec §6a), and the engine finds them again at its next start.
/// The real brokers in the app, fakes in tests.
public struct BrokerRuntime: Sendable {
    /// Whether a transport starts the session's broker or attaches to the one that runs.
    public enum Use: Sendable, Equatable {
        case launch, attach
    }

    /// The transport of a session's agent under its broker. `spec` is what a launch runs;
    /// an attach runs nothing and ignores it.
    public var transport: @Sendable (_ sessionId: String, _ agent: AgentKind, _ use: Use, _ spec: TransportSpec) -> any AgentTransport
    /// What `<data>/agents` holds (`BrokerScanner`). Never run on the engine's actor.
    public var scan: @Sendable () async -> BrokerScanReport
    /// One session's entry, nil when it has no folder (`BrokerScanner.scan(sessionId:)`):
    /// no other session's broker is probed, so none that is launching is told `busy`.
    public var scanSession: @Sendable (_ sessionId: String) async -> BrokerScan?
    /// False when this build's broker program could not be installed: nothing is launched
    /// under a broker (a launch runs the agent as the host's own process), while running
    /// brokers are still scanned, attached, drained and their agents reaped.
    public var launches = true
    /// Sends `SIGTERM` to the broker `identity` names, when that process still is it (same
    /// pid, group and start time). False when it is not, and then nothing was sent.
    public var terminate: @Sendable (_ broker: ProcessIdentity) -> Bool
    /// Whether a process holds the session's folder: its broker still runs.
    public var isHeld: @Sendable (_ sessionId: String) -> Bool
    /// Deletes the session's folder (its journal and `meta.json`). False when it is not a
    /// private folder of this user, or could not be deleted.
    public var removeFolder: @Sendable (_ sessionId: String) -> Bool
    /// The pause between two looks at a broker that was told to end.
    public var sleep: @Sendable (Duration) async -> Void
    /// How long a drained broker has to end before it is given up on (and shown, not reaped).
    public var drainLimit: Duration
    public var drainPoll: Duration

    public init(
        transport: @escaping @Sendable (_ sessionId: String, _ agent: AgentKind, _ use: Use, _ spec: TransportSpec) -> any AgentTransport,
        scan: @escaping @Sendable () async -> BrokerScanReport,
        scanSession: @escaping @Sendable (_ sessionId: String) async -> BrokerScan?,
        terminate: @escaping @Sendable (_ broker: ProcessIdentity) -> Bool,
        isHeld: @escaping @Sendable (_ sessionId: String) -> Bool,
        removeFolder: @escaping @Sendable (_ sessionId: String) -> Bool,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        drainLimit: Duration = .seconds(15), drainPoll: Duration = .milliseconds(100)
    ) {
        self.transport = transport
        self.scan = scan
        self.scanSession = scanSession
        self.terminate = terminate
        self.isHeld = isHeld
        self.removeFolder = removeFolder
        self.sleep = sleep
        self.drainLimit = drainLimit
        self.drainPoll = drainPoll
    }
}

extension BrokerRuntime {
    /// The real brokers of the data folder `dataRoot`, of this app's `build` (whose copy
    /// `BrokerLauncher.install` put in place). `keepAwake` is the user's setting: a broker
    /// with no host attached keeps the Studio awake while its agent works. What reads and
    /// signals the system is named by the caller (`BrokerScanner.isRunning`, `kill`): the
    /// composition root names the real ones, a test fakes.
    public static func live(
        dataRoot: URL, build: String, keepAwake: Bool, isRunning: @escaping @Sendable (ProcessIdentity) -> Bool,
        signal: @escaping @Sendable (Int32, Int32) -> Int32
    ) -> BrokerRuntime {
        let paths = BrokerPaths(dataRoot: dataRoot)
        let launcher = BrokerLauncher(paths: paths)
        let scanner = BrokerScanner(paths: paths, build: build, isRunning: isRunning)
        return BrokerRuntime(
            transport: { sessionId, agent, use, spec in
                let mode: BrokerTransport.Mode = switch use {
                case .attach: .attach(sessionId: sessionId)
                case .launch:
                    .launch(BrokerArguments(
                        sessionId: sessionId, dataRoot: dataRoot, agent: spec, ephemeralPrefixes: ephemeralPrefixes(of: agent),
                        keepAwake: keepAwake, detach: true))
                }
                return BrokerTransport(mode: mode, paths: paths, launcher: launcher, build: build)
            },
            scan: { await scanner.report() },
            scanSession: { await scanner.scan(sessionId: $0) },
            terminate: { terminate($0, isRunning: isRunning, signal: signal) },
            isHeld: { sessionId in
                guard let folder = try? paths.folder(sessionId) else { return false }
                return BrokerScanner.isLocked(folder)
            },
            removeFolder: { removeFolder(of: $0, in: paths) })
    }

    /// The lines of `agent` its broker may drop first (`BrokerArguments.ephemeralPrefixes`).
    static func ephemeralPrefixes(of agent: AgentKind) -> [Data] {
        switch agent {
        case .claude: ClaudeLaunch.ephemeralPrefixes
        case .codex: CodexLaunch.ephemeralPrefixes
        case .unknown: []
        }
    }

    /// `SIGTERM` to the broker, only while `identity` still names it.
    static func terminate(
        _ identity: ProcessIdentity, isRunning: (ProcessIdentity) -> Bool, signal: (Int32, Int32) -> Int32
    ) -> Bool {
        guard identity.pid > 1, isRunning(identity) else { return false }
        return signal(identity.pid, SIGTERM) == 0
    }

    /// Deletes `<agents>/<sessionId>`: only a private folder of this user inside a private
    /// `agents` folder, neither of them a link, and only for a session id (a UUID, so the
    /// name cannot leave `agents`).
    static func removeFolder(of sessionId: String, in paths: BrokerPaths) -> Bool {
        guard SystemJournalFiles.isPrivateDirectory(paths.agents.path), let folder = try? paths.folder(sessionId),
              SystemJournalFiles.isPrivateDirectory(folder.path)
        else { return false }
        do {
            try FileManager.default.removeItem(at: folder)
            return true
        } catch {
            return false
        }
    }
}

extension AgentRuntime {
    /// This runtime with its agents under brokers (`broker`).
    public func brokered(by broker: BrokerRuntime) -> AgentRuntime {
        var runtime = self
        runtime.broker = broker
        return runtime
    }
}
