import Foundation

/// Which process an agent runs as. The engine stores it to find a crashed host's orphans:
/// pid, group and start time must all match before anything is killed.
public struct ProcessIdentity: Sendable, Equatable, Codable {
    public let pid: Int32
    public let pgid: Int32
    public let startedAt: Date

    public init(pid: Int32, pgid: Int32, startedAt: Date) {
        self.pid = pid
        self.pgid = pgid
        self.startedAt = startedAt
    }
}

/// How an agent's process ended.
public struct AgentExit: Sendable, Equatable {
    public enum Reason: String, Sendable {
        /// The host stopped it.
        case requested
        /// It ended by itself with an exit status, zero or not.
        case endOfStream
        /// A signal nobody asked for ended it, or how it ended could not be read.
        case crashed
    }

    public let status: Int32?
    public let signal: Int32?
    public let reason: Reason
    /// The end of its stderr, bounded and redacted by the transport: for the log, and
    /// untrusted text wherever it is shown.
    public let stderrTail: String
    /// How many of its last lines its broker could neither journal nor deliver before it
    /// gave up: 0 unless the journal refused while the session was ending. They are gone.
    public let lost: Int

    public init(status: Int32?, signal: Int32?, reason: Reason, stderrTail: String, lost: Int = 0) {
        self.status = status
        self.signal = signal
        self.reason = reason
        self.stderrTail = stderrTail
        self.lost = max(lost, 0)
    }
}

/// What a transport reports, in order. `exited` is always the last event.
public enum TransportEvent: Sendable, Equatable {
    /// One line of the agent's stdout, without its newline. Untrusted bytes.
    case line(Data)
    /// A line longer than the transport reads was dropped.
    case oversizedLine(bytes: Int)
    case exited(AgentExit)
}

public enum TransportFailure: Error, Equatable, Sendable {
    case notExecutable(String), spawnFailed(errno: Int32), notRunning, writeFailed(errno: Int32), lineTooLong(bytes: Int)
}

/// What to run: an executable and an argument array, never a shell line.
public struct TransportSpec: Sendable, Equatable {
    public let executable: URL
    public let arguments: [String]
    /// The child's whole environment (nothing else is inherited).
    public let environment: [String: String]
    public let workingDirectory: URL

    public init(executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }
}

/// One agent process and its line-delimited stdin and stdout. A driver owns exactly one.
public protocol AgentTransport: Sendable {
    /// Spawns the process, once. The stream ends after `exited`.
    func start() throws(TransportFailure) -> AsyncStream<TransportEvent>
    /// Writes one line to the agent's stdin; the transport adds the newline.
    func write(_ line: Data) async throws(TransportFailure)
    func closeInput() async
    /// Closes stdin, waits `grace`, then terminates and finally kills the process group.
    func stop(grace: Duration) async -> AgentExit
    /// Nil before `start` and after the process is gone.
    func identity() async -> ProcessIdentity?
}
