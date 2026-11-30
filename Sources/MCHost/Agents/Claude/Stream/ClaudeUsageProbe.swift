import Foundation
import MCProtocol

/// Reads Claude's subscription windows on a short-lived `claude -p` that is sent no message:
/// the `initialize` and `get_usage` control requests, then its input is closed and it is
/// stopped. No model turn runs. `initialize` does start Claude as the terminal would: the
/// user's `SessionStart` hooks run (recorded in `claude/handshake.agentscript`), so the host
/// runs it only on the user's click (`HostEngine.refreshUsage`). The login
/// must be a subscription of Anthropic's own (`apiProvider` `firstParty` with a
/// `subscriptionType`), as for a session, or nothing is asked. Lines are bounded
/// (`UsageProbeLines`) and the whole read is bounded by `timeLimit`.
enum ClaudeUsageProbe {
    static let timeLimit: Duration = .seconds(30)
    /// The launch line: stream-json in and out, nothing that trims what Claude loads.
    static let arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
    static let initializeId = "usage-probe-1"
    static let usageId = "usage-probe-2"
    static let initializeLine = ClaudeOutbound.initialize.line(requestId: initializeId)
    static let usageLine = ClaudeOutbound.getUsage.line(requestId: usageId)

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
        guard let reply = ClaudeInitializeReply(try await response(to: initializeId, &lines)) else { throw .unreadable }
        guard let version = reply.version.flatMap(AgentVersion.parse), version >= ClaudeLaunch.minimumVersion else {
            throw .unsupported
        }
        guard reply.apiProvider == ClaudeSession.firstPartyProvider, reply.subscription != nil else { throw .notSubscription }
        try await UsageProbeRun.write(usageLine, to: transport)
        let usage = try await response(to: usageId, &lines)
        await transport.closeInput()
        guard let limits = ClaudeUsage.limits(usageReply: usage, at: clock()) else { throw .unreadable }
        return limits
    }

    /// The answer to control request `id`; every other line is passed over, at most
    /// `UsageProbeLines.maxLines` of them.
    private static func response(to id: String, _ lines: inout UsageProbeLines) async throws(UsageProbeFailure) -> JSONValue {
        for _ in 0..<UsageProbeLines.maxLines {
            guard case .controlResponse(id, let result)? = ClaudeInbound.decode(try await lines.next()) else { continue }
            guard case .success(let value) = result else { throw .refused }
            return value
        }
        throw .tooMuchOutput
    }
}
