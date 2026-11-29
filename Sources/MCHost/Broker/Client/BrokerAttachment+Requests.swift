import Darwin
import Foundation

/// What a host asks of its broker: the answers that wait for the attach, writes, the end of
/// input, compaction and the stop.
extension BrokerAttachment {
    func replay() async -> TransportReplay? {
        await attached()
        return replayed
    }

    func identity() async -> ProcessIdentity? {
        await attached()
        return agent
    }

    func currentFailure() async -> BrokerFailure? {
        await attached()
        return failure
    }

    func position() -> Int64 {
        takenSeq
    }

    /// Sends one line and waits for the broker's answer. Nil when the agent has taken it.
    func write(_ line: Data, id: UUID) async -> TransportFailure? {
        guard line.count <= limits.maxLineBytes else { return .lineTooLong(bytes: line.count) }
        // The agent would read a line with a newline as two messages.
        guard !line.contains(UInt8(ascii: "\n")) else { return .writeFailed(errno: EINVAL) }
        await attached()
        guard phase == .live else { return .notRunning }
        guard pending[id] == nil else { return .writeFailed(errno: EALREADY) }
        // One line always fits when nothing waits; beyond that both the count and the bytes are bounded.
        guard pending.isEmpty || pending.count < limits.maxPendingWrites && pendingBytes + line.count <= limits.maxPendingWriteBytes else {
            return .writeFailed(errno: EAGAIN)
        }
        pendingBytes += line.count
        writeCount += 1
        let timer = Task { [clock, limits] in
            guard (try? await clock.sleep(limits.writeTimeout)) != nil else { return }
            self.resolve(id, .writeFailed(errno: ETIMEDOUT))
        }
        return await withCheckedContinuation { continuation in
            pending[id] = PendingWrite(order: writeCount, line: line, continuation: continuation, timer: timer)
            // Its answer comes behind the agent's lines: they are read on, up to the hard bound.
            makeRoom()
            // Without a connection it is sent after the reconnect, behind what waits already.
            link?.send(.write(id: id, line: line))
        }
    }

    func resolve(_ id: UUID, _ failure: TransportFailure?) {
        guard let write = pending.removeValue(forKey: id) else { return }
        pendingBytes -= write.line.count
        write.timer.cancel()
        write.continuation.resume(returning: failure)
    }

    func refused(_ id: UUID, _ reason: String) {
        guard let write = pending[id] else { return }
        resolve(id, Self.failure(refusal: reason, bytes: write.line.count))
    }

    /// A broker's reason for refusing a write (`BrokerRefusal`), as the failure a driver
    /// knows. A reason this build does not know is an I/O failure: never a success.
    static func failure(refusal reason: String, bytes: Int) -> TransportFailure {
        switch reason {
        case BrokerRefusal.diskFull: .writeFailed(errno: ENOSPC)
        case BrokerRefusal.journalFull: .writeFailed(errno: EDQUOT)
        case BrokerRefusal.lineTooLarge: .lineTooLong(bytes: bytes)
        case BrokerRefusal.invalidLine: .writeFailed(errno: EINVAL)
        case BrokerRefusal.agentExited: .notRunning
        case BrokerRefusal.inputClosed, BrokerRefusal.notDelivered: .writeFailed(errno: EPIPE)
        case BrokerRefusal.agentNotReading: .writeFailed(errno: EAGAIN)
        default: .writeFailed(errno: EIO)
        }
    }

    func closeInput() async {
        await attached()
        guard phase == .live, !inputClosed else { return }
        inputClosed = true
        link?.send(.closeInput)
    }

    /// Nothing at or before `seq` is needed any more. Never past what the reader has taken,
    /// and only ever forwards. Without a connection it goes out after the reconnect.
    func checkpoint(through seq: Int64) {
        let through = min(seq, takenSeq)
        guard phase == .live, through > checkpointed else { return }
        checkpointed = through
        link?.send(.checkpoint(seq: through))
    }

    /// Everything up to `seq` is kept for good. Never past what the reader has taken, and
    /// only ever forwards. Without a connection it goes out after the reconnect.
    func pin(through seq: Int64) {
        let through = min(seq, takenSeq)
        guard phase == .live, through > pinned else { return }
        pinned = through
        link?.send(.pin(seq: through))
    }

    /// Asks the broker to stop the agent, and waits for the exit: at most `grace` and
    /// `limits.stopMargin`. After that the connection is given up with `.stopTimedOut`, and
    /// the result says "crashed" only because a stop must return an exit: none was seen.
    func stop(grace: Duration) async -> AgentExit {
        await attached()
        if let exit { return exit }
        guard phase == .live else { return Self.crashed }
        let graceMs = Self.milliseconds(grace)
        // A second stop counts with the broker only when its grace is shorter.
        if stopGraceMs.map({ graceMs < $0 }) ?? true {
            stopGraceMs = graceMs
            link?.send(.stop(graceMs: graceMs))
            makeRoom()
        }
        let timer = Task { [clock, limits] in
            guard (try? await clock.sleep(.milliseconds(graceMs) + limits.stopMargin)) != nil else { return }
            self.lose(.stopTimedOut)
        }
        let exit = await withCheckedContinuation { stopWaiters.append($0) }
        timer.cancel()
        return exit
    }

    /// A grace as the wire carries it: whole milliseconds, 0 to `BrokerProtocol.maxGraceMs`.
    static func milliseconds(_ grace: Duration) -> Int {
        let (seconds, attoseconds) = grace.components
        let limit = Int64(BrokerProtocol.maxGraceMs)
        guard seconds < limit / 1_000 else { return Int(limit) }
        return Int(max(max(seconds, -1) * 1_000 + attoseconds / 1_000_000_000_000_000, 0))
    }
}
