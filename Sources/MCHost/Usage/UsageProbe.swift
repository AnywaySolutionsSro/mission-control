import Foundation
import MCProtocol

/// Why a usage probe read nothing. Words for the host's log only.
enum UsageProbeFailure: Error, Equatable, Sendable {
    /// The agent is not installed, not usable or signed out: nothing was started.
    case unavailable
    /// The process could not be started.
    case spawn
    /// It did not answer within the probe's time limit.
    case timedOut
    /// It ended, or wrote more than `UsageProbeLines.maxLines` lines, before it answered.
    case ended, tooMuchOutput
    /// A line could not be written to it.
    case writeFailed
    /// It is a version Octopod does not drive, or its login is not a subscription.
    case unsupported, notSubscription
    /// It refused a request, or its answer named no window.
    case refused, unreadable
}

/// What a usage probe reads: the agent's lines, bounded. At most `maxLines` lines are read
/// in all, and a line longer than `maxLineBytes` is skipped unread: a usage answer is small.
struct UsageProbeLines {
    static let maxLines = 64
    static let maxLineBytes = 64 * 1_024

    private var iterator: AsyncStream<TransportEvent>.Iterator
    private var read = 0

    init(_ lines: AsyncStream<TransportEvent>) {
        iterator = lines.makeAsyncIterator()
    }

    /// The next line short enough to read, or a failure once the process ended or the line
    /// budget is spent.
    mutating func next() async throws(UsageProbeFailure) -> Data {
        while read < Self.maxLines {
            switch await iterator.next() {
            case .line(let data)?:
                read += 1
                if data.count <= Self.maxLineBytes { return data }
            case .oversizedLine?:
                read += 1
            case .exited?, nil:
                throw .ended
            }
        }
        throw .tooMuchOutput
    }
}

/// Runs one short-lived probe on `transport` (a usage read, or Codex's folder trust): starts
/// it, runs `exchange` within `timeLimit` of awake time (`sleep`), and stops the process
/// whatever happened, at once.
enum UsageProbeRun {
    static func run<Value: Sendable>(
        _ transport: any AgentTransport, timeLimit: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = BoundedWork.suspendingSleep,
        _ exchange: @escaping @Sendable (UsageProbeLines) async -> Result<Value, UsageProbeFailure>
    ) async -> Result<Value, UsageProbeFailure> {
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            return .failure(.spawn)
        }
        let outcome = await BoundedWork.run(within: timeLimit, sleep: sleep) { await exchange(UsageProbeLines(lines)) }
        _ = await transport.stop(grace: .zero)
        switch outcome {
        case .finished(let result): return result
        case .late: return .failure(.timedOut)
        }
    }

    /// Writes one line, mapping a failure to `writeFailed`.
    static func write(_ line: Data, to transport: any AgentTransport) async throws(UsageProbeFailure) {
        do {
            try await transport.write(line)
        } catch {
            throw .writeFailed
        }
    }
}
