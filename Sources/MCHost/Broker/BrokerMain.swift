import Darwin
import Dispatch
import Foundation
import Synchronization

/// What `octopod-agentd` takes from the system it runs on. A test replaces the parts it
/// must not really do: starting a process, holding a power assertion, waiting for a signal.
public struct BrokerSystem: Sendable {
    /// The process's environment. It never configures the broker: the agent gets it, scrubbed.
    var environment: [String: String]
    /// This program's own file, for launcher mode.
    var executable: URL?
    /// The broker's build name, for `welcome` and `meta.json`.
    var build: String
    var power: any PowerAssertions
    var makeTransport: @Sendable (TransportSpec) -> any AgentTransport
    var files: any JournalFiles
    var journal = JournalLimits()
    var isAlive: @Sendable (Int32) -> Bool
    var clock: BrokerClock
    var now: @Sendable () -> Date
    var spawn: BrokerDetach.Spawner
    /// Calls the block when the process is asked to end. What it returns is kept for as
    /// long as the broker runs.
    var onTerminate: @Sendable (@escaping @Sendable () -> Void) -> any Sendable
    var server = BrokerServer.Options()
    /// How long the launcher waits for its copy to report.
    var readyTimeout: Duration = .seconds(10)
    /// Where a broker started with `--report-ready` writes its status.
    var readyDescriptor = BrokerDetach.readyDescriptor

    public static var live: BrokerSystem {
        let executable = Bundle.main.executableURL
        return BrokerSystem(
            environment: ProcessInfo.processInfo.environment, executable: executable, build: build(of: executable),
            power: IOKitPowerAssertions(), makeTransport: { SubprocessTransport($0) }, files: SystemJournalFiles(),
            isAlive: isAlive, clock: .live, now: Date.init, spawn: BrokerDetach.spawnDetached, onTerminate: watching(SIGTERM))
    }

    /// The build an installed broker was copied as: the host installs it as
    /// `octopod-agentd-<build>` (`BrokerPaths.installedBinary`). Any other file is a
    /// development build.
    static func build(of executable: URL?) -> String {
        let prefix = BrokerArguments.program + "-"
        guard let name = executable?.lastPathComponent, name.hasPrefix(prefix), BrokerProtocol.isBuild(String(name.dropFirst(prefix.count)))
        else { return "dev" }
        return String(name.dropFirst(prefix.count))
    }

    /// Whether a process with this id exists. One of another user exists too (`EPERM`).
    @Sendable static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Replaces the signal's default action (ending the process at once) with a call of the
    /// block, on a queue of its own.
    static func watching(_ number: Int32) -> @Sendable (@escaping @Sendable () -> Void) -> any Sendable {
        { handler in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: DispatchQueue(label: "octopod.broker.signal"))
            source.setEventHandler { handler() }
            source.resume()
            return SignalWatch(source: source)
        }
    }

    /// Keeps a signal source alive, and ends it when it is dropped.
    final class SignalWatch: @unchecked Sendable {
        private let source: any DispatchSourceSignal

        init(source: any DispatchSourceSignal) {
            self.source = source
        }

        deinit { source.cancel() }
    }
}

enum BrokerStartFailure: Error, Equatable {
    /// The session's folder already holds a journal with records: an earlier broker's. A
    /// new agent's lines must never follow another agent's in one journal.
    case journalNotEmpty
}

/// The whole of `octopod-agentd`: the executable's `main` only calls `run`.
///
/// - With `--detach` it is the **launcher**: it starts itself again as a process of its own
///   (`BrokerDetach`), waits for that copy to report how it started, and returns its status.
/// - Without, it is the **broker**: it makes the session's folder private, takes the folder's
///   lock, opens the journal, listens on the session's socket, runs the agent until it exits,
///   and removes the socket.
public enum BrokerMain {
    /// The file whose lock says that a broker owns the session's folder.
    static let lockName = "broker.lock"

    /// Runs the program and returns its exit status (`BrokerStatus`). It blocks the calling
    /// thread until the agent has exited.
    public static func run(_ argv: [String], system: BrokerSystem = .live) -> Int32 {
        guard let arguments = try? BrokerArguments.parse(argv) else { return BrokerStatus.usage }
        if arguments.detach { return launch(arguments, system: system) }
        let status = Status()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let code = await serve(arguments, system: system)
            status.value.withLock { $0 = code }
            done.signal()
        }
        done.wait()
        return status.value.withLock { $0 }
    }

    private final class Status: Sendable {
        let value = Mutex<Int32>(BrokerStatus.ok)
    }

    static func launch(_ arguments: BrokerArguments, system: BrokerSystem) -> Int32 {
        guard let executable = system.executable,
              let status = try? BrokerDetach.relaunchDetached(
                  arguments, executable: executable, environment: system.environment, readyTimeout: system.readyTimeout, spawn: system.spawn)
        else { return BrokerStatus.spawnFailed }
        return status
    }

    /// Tells the launcher once how the broker started, when it was asked to.
    private final class Readiness: Sendable {
        private let descriptor: Mutex<Int32?>

        init(_ descriptor: Int32?) {
            self.descriptor = Mutex(descriptor)
        }

        func report(_ status: Int32) {
            let descriptor = descriptor.withLock { descriptor in
                defer { descriptor = nil }
                return descriptor
            }
            if let descriptor { BrokerDetach.report(status, to: descriptor) }
        }
    }

    /// Runs one session's broker until its agent has exited.
    static func serve(_ arguments: BrokerArguments, system: BrokerSystem) async -> Int32 {
        let readiness = Readiness(arguments.reportsReady ? system.readyDescriptor : nil)
        let log = BrokerLog(sessionId: arguments.sessionId)
        do {
            return try await host(arguments, system: system, readiness: readiness)
        } catch {
            let status = status(for: error)
            log.note(.notStarted, status)
            readiness.report(status)
            return status
        }
    }

    /// Another broker in the way is `busy`; anything else that keeps the broker from
    /// starting is `unusable`.
    static func status(for error: any Error) -> Int32 {
        if error as? HostLockError == .alreadyRunning || error as? BrokerSocketError == .alreadyRunning { return BrokerStatus.busy }
        return BrokerStatus.unusable
    }

    private static func host(_ arguments: BrokerArguments, system: BrokerSystem, readiness: Readiness) async throws -> Int32 {
        let paths = BrokerPaths(dataRoot: arguments.dataRoot)
        // The data folder and `agents/` are 0700 and this user's, or nothing is touched.
        try HostPaths.secureDirectory(arguments.dataRoot.path)
        try HostPaths.secureDirectory(paths.agents.path)
        let folder = try paths.folder(arguments.sessionId)
        try system.files.prepare(folder)
        // One writer per journal folder: the kernel drops the lock when this process ends.
        let lock = try HostLock.acquire(at: folder.appendingPathComponent(lockName, isDirectory: false))
        let journal = try Journal(
            directory: folder, limits: system.journal, ephemeralPrefixes: arguments.ephemeralPrefixes, files: system.files, clock: system.now)
        guard journal.lastSeq == 0 else { throw BrokerStartFailure.journalNotEmpty }

        // The agent gets this process's environment without what would bill an API key or
        // point the CLI at another home. Nothing in it comes from the argument array.
        let spec = TransportSpec(
            executable: arguments.agent.executable, arguments: arguments.agent.arguments,
            environment: AgentEnvironment.scrubbed(system.environment, path: nil), workingDirectory: arguments.agent.workingDirectory)
        let broker = AgentBroker(
            arguments: arguments, transport: system.makeTransport(spec), journal: journal, power: system.power,
            isAlive: system.isAlive, clock: system.clock, build: system.build)
        // The socket is bound before the agent starts: when another broker listens on it,
        // no agent was started.
        let server = BrokerServer(path: try paths.socket(arguments.sessionId).path, broker: broker, options: system.server)
        try server.start()
        let watch = system.onTerminate { Task { await broker.terminate() } }
        // The launcher learns that the socket is bound and the agent runs, or why not: as
        // soon as that is known, and at the latest with the status the broker ends with.
        async let started: Void = readiness.report(await broker.ready())
        let status = await broker.run()
        await started
        readiness.report(status)
        await server.stop()
        withExtendedLifetime((lock, watch)) {}
        return status
    }
}
