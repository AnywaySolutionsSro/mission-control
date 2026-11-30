import Foundation

public enum ProcessRunnerError: Error, Equatable, Sendable {
    case timedOut
    case outputTooLarge
    /// The executable path or an argument contains NUL; nothing was launched.
    case invalidArgument
    /// A test ran a real process without opting in (`RealProcesses`); nothing was launched.
    case refusedInTests
}

/// `ProcessRunning` backed by `Foundation.Process`. Arguments are passed as an array.
///
/// Each call has a deadline (SIGTERM, then SIGKILL after `killGrace`), follows Task
/// cancellation, and caps captured stdout and stderr at `outputLimit` bytes each.
///
/// A call holds three threads of its own (the wait and two pipe readers) and no thread of
/// Dispatch's shared pool, all ending with the call. The runner does not limit how many calls
/// run at once: that bound is its callers', and each call running costs three threads.
public struct SystemProcessRunner: ProcessRunning {
    public static let defaultTimeout: Duration = .seconds(10)
    public static let defaultKillGrace: Duration = .seconds(1)
    public static let defaultOutputLimit = 8 << 20

    private let timeout: Duration
    private let killGrace: Duration
    private let outputLimit: Int
    /// The environment each process gets; nil: this process's own.
    private let environment: [String: String]?
    /// Makes a run's three pipes (stdin, stdout, stderr). Tests pass their own, to see
    /// that a finished run keeps none of them.
    private let makePipe: @Sendable () -> Pipe

    /// `environment`: what each process gets instead of this process's own environment (the
    /// app gives the agents' probes and updates `AgentEnvironment.scrubbed`).
    public init(
        timeout: Duration = SystemProcessRunner.defaultTimeout,
        killGrace: Duration = SystemProcessRunner.defaultKillGrace,
        outputLimit: Int = SystemProcessRunner.defaultOutputLimit,
        environment: [String: String]? = nil
    ) {
        self.init(timeout: timeout, killGrace: killGrace, outputLimit: outputLimit, environment: environment, makePipe: Pipe.init)
    }

    init(
        timeout: Duration, killGrace: Duration, outputLimit: Int, environment: [String: String]? = nil,
        makePipe: @escaping @Sendable () -> Pipe
    ) {
        self.timeout = timeout
        self.killGrace = killGrace
        self.outputLimit = outputLimit
        self.environment = environment
        self.makePipe = makePipe
    }

    public func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        // Foundation raises an uncatchable exception (aborting the host) on a NUL here.
        guard !executable.path(percentEncoded: false).utf8.contains(0), args.allSatisfy({ !$0.utf8.contains(0) }) else {
            throw ProcessRunnerError.invalidArgument
        }
        guard !RealProcesses.refused else { throw ProcessRunnerError.refusedInTests }
        let supervisor = Supervisor(killGrace: killGrace)
        let timeout = timeout
        let outputLimit = outputLimit
        let (environment, makePipe) = (environment, makePipe)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // A thread of its own for the blocking wait, ending with the run: on
                // Dispatch's shared pool, many long children would hold every thread, and a
                // later run (git included) would start only after one of them ended.
                Thread.detachNewThread {
                    continuation.resume(with: Result {
                        try Self.runBlocking(
                            executable, args, stdin: stdin, environment: environment, supervisor: supervisor,
                            timeout: timeout, outputLimit: outputLimit, makePipe: makePipe
                        )
                    })
                }
            }
        } onCancel: {
            supervisor.stop(.cancelled)
        }
    }

    private static func runBlocking(
        _ executable: URL, _ args: [String], stdin: Data?, environment: [String: String]?, supervisor: Supervisor,
        timeout: Duration, outputLimit: Int, makePipe: () -> Pipe
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        if let environment { process.environment = environment }
        let outPipe = makePipe()
        let errPipe = makePipe()
        let inPipe = makePipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        try process.run()
        supervisor.attach(process)

        let deadline = DispatchWorkItem { supervisor.stop(.timedOut) }
        deadlines.asyncAfter(deadline: .now() + timeout.seconds, execute: deadline)

        let group = DispatchGroup()
        let outBox = DataBox()
        let errBox = DataBox()
        let abandoned = ReaderFlag()
        for (pipe, box) in [(outPipe, outBox), (errPipe, errBox)] {
            group.enter()
            // A thread of its own, not the shared pool: with many children running at once
            // the pool's threads are all waiting on theirs, and a reader queued behind them
            // would start only after the grace below ran out, losing the output.
            Thread.detachNewThread {
                drain(pipe.fileHandleForReading, into: box, limit: outputLimit, until: abandoned) {
                    supervisor.stop(.outputTooLarge)
                }
                group.leave()
            }
        }
        // A child that exits without reading stdin closes the pipe. Suppress SIGPIPE for this
        // descriptor and ignore the resulting write error.
        let writer = inPipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? writer.write(contentsOf: stdin ?? Data())
        try? writer.close()

        process.waitUntilExit()
        deadline.cancel()
        // The cancelled deadline stays queued until its time, and it holds the supervisor:
        // without this the process and its three pipes would stay open for the whole
        // timeout after every call, and a host that runs many short commands would run out
        // of descriptors.
        supervisor.detach()
        // A grandchild may keep a pipe open after the child is gone; do not wait for it forever.
        // The readers then stop at their next look (`readerPoll`), so their threads end with
        // the run instead of living as long as the grandchild. The pipes are not closed under
        // them: a descriptor closed while a reader still uses it could be reused meanwhile.
        if group.wait(timeout: .now() + .seconds(2)) == .timedOut { abandoned.set() }

        if let failure = supervisor.failure { throw failure }
        return ProcessResult(status: process.terminationStatus, stdout: outBox.value, stderr: errBox.value)
    }

    /// How long a reader waits for output before it looks whether the run let go of it.
    static let readerPoll: Int32 = 100

    /// The two system calls a reader makes: wait for input (`poll`, for `POLLIN`, with a
    /// timeout in milliseconds) and `read` it. Tests stand in for them to reach the paths
    /// a signal or a failing descriptor takes.
    struct ReadCalls: Sendable {
        var poll: @Sendable (Int32, Int32) -> Int32 = { descriptor, timeout in
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            return Darwin.poll(&ready, 1, timeout)
        }
        var read: @Sendable (Int32, UnsafeMutableRawBufferPointer) -> Int = { descriptor, buffer in
            Darwin.read(descriptor, buffer.baseAddress, buffer.count)
        }
    }

    /// Reads what arrives, as it arrives, until EOF or an error other than `EINTR` (which is
    /// retried), or until `abandoned` is set; calls `onOverflow` and stops once more than `limit` bytes arrived.
    static func drain(
        _ handle: FileHandle, into box: DataBox, limit: Int, until abandoned: ReaderFlag, calls: ReadCalls = ReadCalls(), onOverflow: () -> Void
    ) {
        let descriptor = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !abandoned.isSet {
            let polled = calls.poll(descriptor, readerPoll)
            // A signal ends the wait early: look again. Any other error ends the reading.
            if polled < 0 { if errno == EINTR { continue } else { return } }
            guard polled > 0 else { continue }
            var count: Int
            repeat {
                count = buffer.withUnsafeMutableBytes { calls.read(descriptor, $0) }
            } while count < 0 && errno == EINTR
            guard count > 0 else { return }
            if box.append(Data(buffer[0..<count])) > limit {
                onOverflow()
                try? handle.close()
                return
            }
        }
    }
}

/// Where deadlines and kill graces fire. A queue of its own is served by a thread of its
/// own when Dispatch's shared pool is busy, so a held pool never delays a run's clock. Its
/// work is a signal or a flag, never a wait.
private let deadlines = DispatchQueue(label: "octopod.process-runner.deadlines")

private extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// Stops one child: SIGTERM, then SIGKILL after the grace period. The first reason wins.
private final class Supervisor: @unchecked Sendable {
    enum Reason { case cancelled, timedOut, outputTooLarge }

    private let lock = NSLock()
    private let killGrace: Duration
    private var process: Process?
    private var reason: Reason?

    init(killGrace: Duration) {
        self.killGrace = killGrace
    }

    var failure: (any Error)? {
        switch lock.withLock({ reason }) {
        case .cancelled: CancellationError()
        case .timedOut: ProcessRunnerError.timedOut
        case .outputTooLarge: ProcessRunnerError.outputTooLarge
        case nil: nil
        }
    }

    func attach(_ newProcess: Process) {
        let alreadyStopped = lock.withLock {
            process = newProcess
            return reason != nil
        }
        if alreadyStopped { terminate(newProcess) }
    }

    /// The process is over: nothing is left to stop.
    func detach() {
        lock.withLock { process = nil }
    }

    func stop(_ newReason: Reason) {
        let target: Process? = lock.withLock {
            if reason == nil { reason = newReason }
            return process
        }
        if let target { terminate(target) }
    }

    private func terminate(_ target: Process) {
        target.terminate()
        let pid = target.processIdentifier
        deadlines.asyncAfter(deadline: .now() + killGrace.seconds) {
            if target.isRunning { kill(pid, SIGKILL) }
        }
    }
}

final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    var value: Data {
        lock.withLock { data }
    }

    /// Appends and returns the new total size.
    func append(_ chunk: Data) -> Int {
        lock.withLock {
            data.append(chunk)
            return data.count
        }
    }
}

/// Set once, read by the pipe readers.
final class ReaderFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() { lock.withLock { value = true } }
}
