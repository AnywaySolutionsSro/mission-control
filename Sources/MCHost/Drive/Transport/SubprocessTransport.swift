import Darwin
import Foundation
import Synchronization

/// One agent process, started with `posix_spawn`, and its line-delimited stdin and stdout.
///
/// - **Hygiene.** An argument array, never a shell. The child leads its own process group,
///   inherits no descriptor but its three pipes, and gets the spec's environment only.
/// - **Bounded input.** stdout is untrusted. A line over `maxLineBytes` is dropped and
///   reported; at most `maxQueuedLines` lines or `maxQueuedBytes` bytes wait for the driver,
///   and past that nothing more is read, so the pipe pushes back on the agent. stderr is kept
///   as a redacted tail of `stderrTailBytes`.
/// - **The exit is authoritative.** When the process exits, what is left of its group is
///   killed and `exited` ends the stream, even if a descendant still holds a pipe.
///
/// **Whoever starts it stops it.** The process ends by itself or through `stop(grace:)`;
/// nothing else ends it. A driver whose task is cancelled, or that gives up on the stream,
/// must still call `stop`: cancelling the reading task or dropping the stream only discards
/// the output (so the agent is never held back by lines nobody will read), it does not end
/// the agent. While a stream is read slowly, unread lines hold the reader back; that is the
/// back-pressure. Three threads, four descriptors and the transport itself live until the
/// process has exited and its output was read, discarded or dropped with the stream.
public final class SubprocessTransport: AgentTransport {
    public struct Limits: Sendable, Equatable {
        /// The longest line read from the agent or written to it.
        public var maxLineBytes: Int
        public var maxQueuedLines: Int
        public var maxQueuedBytes: Int
        public var stderrTailBytes: Int

        public init(
            maxLineBytes: Int = 8 << 20, maxQueuedLines: Int = 1_024, maxQueuedBytes: Int = 32 << 20,
            stderrTailBytes: Int = 16 << 10
        ) {
            self.maxLineBytes = maxLineBytes
            self.maxQueuedLines = maxQueuedLines
            self.maxQueuedBytes = maxQueuedBytes
            self.stderrTailBytes = stderrTailBytes
        }
    }

    private enum Phase {
        case idle
        /// `start()` is spawning the process, outside the lock.
        case starting
        case running(ProcessIdentity)
        case exited(AgentExit)
    }

    private struct State {
        var phase = Phase.idle
        /// The write end of the agent's stdin, while it is open. Closed on `writes` only.
        var stdin: Int32?
        /// Readable once the process exited: what a write blocked on a full pipe also waits for.
        var exitSignal: Int32 = -1
        var stopRequested = false
        /// The process was collected: its group id may belong to another process by now.
        var reaped = false
        var exitWaiters: [Int: CheckedContinuation<AgentExit?, Never>] = [:]
        var lastWaiter = 0
    }

    /// The descriptors and hand-over points of one started process.
    private final class Child: Sendable {
        let pid: Int32
        let stdout: Int32
        let stderr: Int32
        /// A pipe nothing is written to: closing `exitWrite` makes `exitRead` readable.
        let exitRead: Int32
        let exitWrite: Int32
        let outputDone = DispatchSemaphore(value: 0)
        let errorsDone = DispatchSemaphore(value: 0)
        /// The end of stderr, and how many bytes of stderr there were in all.
        let stderrTail = Mutex((bytes: Data(), total: 0))

        init(pid: Int32, stdout: Int32, stderr: Int32, exitRead: Int32, exitWrite: Int32) {
            self.pid = pid
            self.stdout = stdout
            self.stderr = stderr
            self.exitRead = exitRead
            self.exitWrite = exitWrite
        }
    }

    /// Abandons the queue when the stream that reads it is gone. The stream's closure holds
    /// the only reference, so this runs when the stream is dropped, read or not.
    private final class StreamOwner: Sendable {
        let queue: LineQueue

        init(_ queue: LineQueue) {
            self.queue = queue
        }

        deinit { queue.abandon() }
    }

    /// How long, in milliseconds, a write that found the pipe closed waits to learn that the
    /// process exited.
    /// The pipe closes a moment before the exit is seen; an agent that only closed its stdin
    /// and runs on costs a failing write this long.
    static let exitNotice: Int32 = 500
    /// A stop never waits less than this between its steps, so a zero grace cannot spin.
    static let minimumGrace: Duration = .milliseconds(10)
    private static let newline: UInt8 = 0x0A

    private let spec: TransportSpec
    private let limits: Limits
    private let clock: @Sendable () -> Date
    private let startTime: @Sendable (Int32) -> Date?
    private let exitNotice: Int32
    private let state = Mutex(State())
    private let queue: LineQueue
    /// Writes and the closing of stdin, in order, off the caller's thread: a write can block.
    private let writes = DispatchQueue(label: "octopod.transport.stdin")

    /// `clock` dates the process only when the kernel cannot say when it started.
    public convenience init(_ spec: TransportSpec, limits: Limits = .init(), clock: @escaping @Sendable () -> Date = Date.init) {
        self.init(spec, limits: limits, clock: clock, startTime: Spawn.startTime(of:), exitNotice: Self.exitNotice)
    }

    init(
        _ spec: TransportSpec, limits: Limits, clock: @escaping @Sendable () -> Date,
        startTime: @escaping @Sendable (Int32) -> Date?, exitNotice: Int32
    ) {
        self.exitNotice = exitNotice
        self.spec = spec
        self.limits = limits
        self.clock = clock
        self.startTime = startTime
        queue = LineQueue(maxLines: limits.maxQueuedLines, maxBytes: limits.maxQueuedBytes)
    }

    /// Lines waiting for the driver (for tests).
    var queuedLines: Int { queue.count }

    // MARK: AgentTransport

    public func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        // A test that did not opt in never runs a real process (`RealProcesses`).
        guard !RealProcesses.refused else { throw .spawnFailed(errno: EPERM) }
        let child = try launch()
        Thread.detachNewThread { [self] in pumpOutput(of: child) }
        Thread.detachNewThread { [self] in pumpErrors(of: child) }
        Thread.detachNewThread { [self] in supervise(child) }
        let owner = StreamOwner(queue)
        return AsyncStream(unfolding: { await owner.queue.next() }, onCancel: { [queue] in queue.abandon() })
    }

    public func write(_ line: Data) async throws(TransportFailure) {
        guard line.count <= limits.maxLineBytes else { throw .lineTooLong(bytes: line.count) }
        // One call is one line: a newline inside would be read as a second message.
        guard !line.contains(Self.newline) else { throw .writeFailed(errno: EINVAL) }
        let result: Result<Void, TransportFailure> = await withCheckedContinuation { continuation in
            writes.async { [self] in continuation.resume(returning: writeNow(line + [Self.newline])) }
        }
        try result.get()
    }

    /// Closes stdin after the writes made before it. It waits for those writes.
    public func closeInput() async {
        await withCheckedContinuation { continuation in
            writes.async { [self] in
                closeStdin()
                continuation.resume()
            }
        }
    }

    public func stop(grace: Duration) async -> AgentExit {
        state.withLock { state in
            // Stopped before it started: it never runs.
            if case .idle = state.phase { state.phase = .exited(Self.exit(waitStatus: nil, requested: true, stderrTail: "")) }
            state.stopRequested = true
        }
        writes.async { [self] in closeStdin() }
        return await exit(escalating: [SIGTERM], every: max(grace, Self.minimumGrace))
    }

    public func identity() async -> ProcessIdentity? {
        state.withLock { state in
            guard case .running(let identity) = state.phase else { return nil }
            return identity
        }
    }

    // MARK: Start

    private func launch() throws(TransportFailure) -> Child {
        try state.withLock { state throws(TransportFailure) in
            guard case .idle = state.phase else { throw .notRunning }
            state.phase = .starting
        }
        var opened: [Int32] = []
        var started = false
        defer {
            if !started {
                // A failed start is final: this transport never runs.
                opened.forEach { close($0) }
                finish(Self.exit(waitStatus: nil, requested: false, stderrTail: ""))
            }
        }
        let exitPipe = try Spawn.pipe(&opened)
        let process = try Spawn.process(spec)
        started = true
        let now = clock()
        let identity = ProcessIdentity(pid: process.pid, pgid: process.pid, startedAt: startTime(process.pid) ?? now)
        state.withLock { state in
            state.phase = .running(identity)
            state.stdin = process.stdin
            state.exitSignal = exitPipe.read
        }
        return Child(
            pid: process.pid, stdout: process.stdout, stderr: process.stderr, exitRead: exitPipe.read,
            exitWrite: exitPipe.write)
    }

    /// Records the exit and tells everyone who waits for it.
    private func finish(_ exit: AgentExit) {
        let waiters = state.withLock { state in
            state.phase = .exited(exit)
            defer { state.exitWaiters = [:] }
            return Array(state.exitWaiters.values)
        }
        for waiter in waiters { waiter.resume(returning: exit) }
    }

    // MARK: The three threads of a running process

    private func pumpOutput(of child: Child) {
        var reader = BoundedLineReader(maxLineBytes: limits.maxLineBytes)
        Spawn.pump(child.stdout, exited: child.exitRead) { bytes in reader.feed(bytes) { queue.push($0) } }
        reader.finish { queue.push($0) }
        child.outputDone.signal()
    }

    private func pumpErrors(of child: Child) {
        let limit = max(0, limits.stderrTailBytes)
        Spawn.pump(child.stderr, exited: child.exitRead) { bytes in
            child.stderrTail.withLock { $0 = (Data(($0.bytes + bytes).suffix(limit)), $0.total + bytes.count) }
        }
        child.errorsDone.signal()
    }

    /// Waits for the process, cleans up after it and reports how it ended.
    private func supervise(_ child: Child) {
        let isZombie = Spawn.awaitExit(child.pid)
        let waitStatus = state.withLock { state in
            // The leader is gone and not yet collected, so the group id is still its own:
            // whatever it left in the group goes with it.
            if isZombie { _ = killpg(child.pid, SIGKILL) }
            state.reaped = true
            return Spawn.reap(child.pid)
        }
        close(child.exitWrite)
        child.errorsDone.wait()
        let tail = child.stderrTail.withLock { $0 }
        let exit = Self.exit(
            waitStatus: waitStatus, requested: state.withLock { $0.stopRequested },
            stderrTail: Self.stderrTail(tail.bytes, cut: tail.total > tail.bytes.count))
        finish(exit)
        child.outputDone.wait()
        queue.finish(with: .exited(exit))
        close(child.stdout)
        close(child.stderr)
        // After any write that still looks at these two.
        writes.async { [self] in
            closeStdin()
            close(child.exitRead)
        }
    }

    /// The kept end of stderr as text, with secrets redacted. A tail that was `cut` starts in
    /// the middle of a line, and half a key or half a token is not recognised as a secret:
    /// that first, partial line is left out. A tail without any newline is left out whole.
    static func stderrTail(_ bytes: Data, cut: Bool) -> String {
        var kept = bytes
        if cut { kept = bytes.firstIndex(of: newline).map { bytes[($0 + 1)...] } ?? Data() }
        return LogRedaction.redact(String(decoding: kept, as: UTF8.self))
    }

    static func exit(waitStatus: Int32?, requested: Bool, stderrTail: String) -> AgentExit {
        var status: Int32?
        var signal: Int32?
        if let waitStatus {
            if waitStatus & 0x7F == 0 {
                status = (waitStatus >> 8) & 0xFF
            } else {
                signal = waitStatus & 0x7F
            }
        }
        let reason: AgentExit.Reason
        if requested {
            reason = .requested
        } else if status != nil {
            reason = .endOfStream
        } else {
            reason = .crashed
        }
        return AgentExit(status: status, signal: signal, reason: reason, stderrTail: stderrTail)
    }

    // MARK: Input (on `writes`)

    private func writeNow(_ bytes: Data) -> Result<Void, TransportFailure> {
        let target: (stdin: Int32, exitSignal: Int32)? = state.withLock { state in
            guard case .running = state.phase, let stdin = state.stdin else { return nil }
            return (stdin, state.exitSignal)
        }
        guard let target else { return .failure(.notRunning) }
        return bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let rest = UnsafeRawBufferPointer(rebasing: buffer[sent...])
                var code: Int32 = 0
                let count = Spawn.retrying {
                    let written = Darwin.write(target.stdin, rest.baseAddress, rest.count)
                    code = errno
                    return written
                }
                if count >= 0 {
                    sent += count
                } else if code == EPIPE, Spawn.isReadable(target.exitSignal, withinMilliseconds: exitNotice) {
                    // Nobody reads because the process is gone, not because it closed its stdin.
                    return .failure(.notRunning)
                } else if code != EAGAIN {
                    return .failure(.writeFailed(errno: code))
                } else if !Spawn.waitWritable(target.stdin, exited: target.exitSignal) {
                    return .failure(.notRunning)
                }
            }
            return .success(())
        }
    }

    private func closeStdin() {
        let descriptor = state.withLock { state in
            defer { state.stdin = nil }
            return state.stdin
        }
        if let descriptor { close(descriptor) }
    }

    // MARK: Stop

    /// Waits `grace` for the exit; without one, sends the next of `signals` to the group and
    /// waits again. Once they are used up it is `SIGKILL` each time, which no process outlives.
    private func exit(escalating signals: [Int32], every grace: Duration) async -> AgentExit {
        if let exit = await exit(within: grace) { return exit }
        signalGroup(signals.first ?? SIGKILL)
        return await exit(escalating: Array(signals.dropFirst()), every: grace)
    }

    /// The exit, or nil when the process is still running after `limit`.
    private func exit(within limit: Duration) async -> AgentExit? {
        await withCheckedContinuation { continuation in
            let waiter: Int? = state.withLock { state in
                if case .exited(let exit) = state.phase {
                    continuation.resume(returning: exit)
                    return nil
                }
                state.lastWaiter += 1
                state.exitWaiters[state.lastWaiter] = continuation
                return state.lastWaiter
            }
            guard let waiter else { return }
            Task { [self] in
                try? await Task.sleep(for: limit)
                state.withLock { $0.exitWaiters.removeValue(forKey: waiter) }?.resume(returning: nil)
            }
        }
    }

    /// Signals the whole group and the process itself, unless the process was collected: then
    /// neither id is ours any more. The process is signalled by its own id too because it may
    /// have left its group, and a stop must still end it.
    private func signalGroup(_ signal: Int32) {
        state.withLock { state in
            if !state.reaped, case .running(let identity) = state.phase {
                _ = killpg(identity.pgid, signal)
                _ = kill(identity.pid, signal)
            }
        }
    }
}
