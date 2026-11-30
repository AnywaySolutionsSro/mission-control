import Foundation
import MCProtocol

/// Reads Codex's subscription windows on a short-lived `codex app-server` that loads no
/// thread: `initialize`, `initialized`, `account/rateLimits/read`, then the process is
/// stopped. Nothing else is asked and nothing is written to Codex's state. The answer is read
/// like a session's (`CodexUsage.limits`); lines are bounded (`UsageProbeLines`) and the whole
/// read is bounded by `timeLimit`.
enum CodexUsageProbe {
    static let timeLimit: Duration = .seconds(20)
    static let initializeId: Int64 = 1
    static let readId: Int64 = 2
    /// The three lines the probe writes. Fixed messages, so each always encodes.
    static let initializeLine = JSONRPCMessage.request(id: .number(initializeId), .initialize).encoded()!
    static let initializedLine = JSONRPCMessage.initialized.encoded()!
    static let readLine = JSONRPCMessage.request(id: .number(readId), .accountRateLimitsRead).encoded()!

    static func read(
        transport: any AgentTransport, clock: @escaping @Sendable () -> Date, timeLimit: Duration = timeLimit,
        sleep: @escaping @Sendable (Duration) async throws -> Void = BoundedWork.suspendingSleep
    ) async -> Result<AgentLimits, UsageProbeFailure> {
        await UsageProbeRun.run(transport, timeLimit: timeLimit, sleep: sleep) { lines in
            var lines = lines
            do throws(UsageProbeFailure) {
                return .success(try await exchange(transport, &lines, clock: clock))
            } catch {
                return .failure(error)
            }
        }
    }

    private static func exchange(
        _ transport: any AgentTransport, _ lines: inout UsageProbeLines, clock: @Sendable () -> Date
    ) async throws(UsageProbeFailure) -> AgentLimits {
        try await UsageProbeRun.write(initializeLine, to: transport)
        let hello = try await reply(to: initializeId, &lines)
        guard CodexVersionGate.check(userAgent: WireField.string(hello, "userAgent") ?? "") else { throw .unsupported }
        try await UsageProbeRun.write(initializedLine, to: transport)
        try await UsageProbeRun.write(readLine, to: transport)
        let answer = try await reply(to: readId, &lines)
        guard let limits = CodexUsage.limits(answer["rateLimits"] ?? .null, at: clock()) else { throw .unreadable }
        return limits
    }

    /// The result of request `id`; notifications and other lines are passed over, at most
    /// `UsageProbeLines.maxLines` of them.
    private static func reply(to id: Int64, _ lines: inout UsageProbeLines) async throws(UsageProbeFailure) -> JSONValue {
        for _ in 0..<UsageProbeLines.maxLines {
            switch JSONRPCMessage.decode(try await lines.next()) {
            case .result(.number(id), let value)?: return value
            case .error(.number(id)?, _, _)?: throw .refused
            default: continue
            }
        }
        throw .tooMuchOutput
    }
}
