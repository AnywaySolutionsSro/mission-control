import Foundation
import MCProtocol

/// Codex's trust of one folder, on a short-lived `codex app-server` (CDX1). Octopod never
/// writes Codex's config: it reads Codex's own record, and to record trust it asks Codex.
///
/// - `read`: `initialize`, `initialized`, `config/read {cwd, includeLayers}`. Nothing is written.
/// - `record`, only after the user's click on **Trust this folder in Codex**: the same
///   greeting, `account/read` (the ChatGPT subscription, as a session needs), `config/read`;
///   a folder already trusted is left as it is. Otherwise `thread/start` in that folder with
///   `sandbox: "workspace-write"`: Codex writes `[projects."<folder>"] trust_level = "trusted"`
///   into its own config while it loads such a thread (probes.md, case (b)). No turn is
///   started, and a thread with no turns is never saved (probes.md, "Zero-turn thread").
///   `config/read` then says whether Codex recorded it.
///
/// Trust is judged as a session judges it before it loads a writable thread
/// (`CodexTrust.recordsTrust`). The process is stopped at the end whatever happened; lines and
/// time are bounded as for the usage probe (`UsageProbeRun`, `UsageProbeLines`).
enum CodexTrustProbe {
    static let timeLimit: Duration = .seconds(30)
    static let initializeLine = CodexUsageProbe.initializeLine
    static let initializedLine = CodexUsageProbe.initializedLine

    private enum Id {
        static let initialize: Int64 = 1
        static let account: Int64 = 2
        static let firstRead: Int64 = 3
        static let thread: Int64 = 4
        static let lastRead: Int64 = 5
    }

    static func read(
        transport: any AgentTransport, cwd: String, timeLimit: Duration = timeLimit,
        sleep: @escaping @Sendable (Duration) async throws -> Void = BoundedWork.suspendingSleep
    ) async -> Result<Bool, UsageProbeFailure> {
        await probe(transport, cwd: cwd, timeLimit: timeLimit, sleep: sleep) { (lines: inout UsageProbeLines) async throws(UsageProbeFailure) -> Bool in
            try await greet(transport, &lines)
            return try await trusted(cwd, id: Id.firstRead, transport, &lines)
        }
    }

    static func record(
        transport: any AgentTransport, cwd: String, timeLimit: Duration = timeLimit,
        sleep: @escaping @Sendable (Duration) async throws -> Void = BoundedWork.suspendingSleep
    ) async -> Result<Bool, UsageProbeFailure> {
        await probe(transport, cwd: cwd, timeLimit: timeLimit, sleep: sleep) { (lines: inout UsageProbeLines) async throws(UsageProbeFailure) -> Bool in
            try await greet(transport, &lines)
            try await send(.accountRead, id: Id.account, transport)
            guard let account = try await reply(to: Id.account, &lines)["account"],
                  WireField.string(account, "type") == CodexSession.subscriptionAccount
            else { throw .notSubscription }
            if try await trusted(cwd, id: Id.firstRead, transport, &lines) { return true }
            let params = CodexThreadParams(
                cwd: cwd, sandbox: .workspaceWrite, approvalPolicy: .onRequest, model: nil, effort: nil, hooksEnabled: false)
            try await send(.threadStart(params), id: Id.thread, transport)
            _ = try await reply(to: Id.thread, &lines)
            return try await trusted(cwd, id: Id.lastRead, transport, &lines)
        }
    }

    /// A folder Codex can be asked about: a plain absolute path that shows as it is, the same
    /// rule a session's working directory meets.
    static func isAskable(_ cwd: String) -> Bool {
        CodexTrust.normalized(cwd) == cwd && CodexShown.isClean(cwd, maxLength: CodexShown.pathLength)
    }

    private static func probe(
        _ transport: any AgentTransport, cwd: String, timeLimit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void,
        _ exchange: @escaping @Sendable (inout UsageProbeLines) async throws(UsageProbeFailure) -> Bool
    ) async -> Result<Bool, UsageProbeFailure> {
        guard isAskable(cwd) else { return .failure(.unreadable) }
        return await UsageProbeRun.run(transport, timeLimit: timeLimit, sleep: sleep) { lines in
            var lines = lines
            do throws(UsageProbeFailure) {
                return .success(try await exchange(&lines))
            } catch {
                return .failure(error)
            }
        }
    }

    /// `initialize` (the supported Codex minor) and `initialized`.
    private static func greet(_ transport: any AgentTransport, _ lines: inout UsageProbeLines) async throws(UsageProbeFailure) {
        try await UsageProbeRun.write(initializeLine, to: transport)
        let hello = try await reply(to: Id.initialize, &lines)
        guard CodexVersionGate.check(userAgent: WireField.string(hello, "userAgent") ?? "") else { throw .unsupported }
        try await UsageProbeRun.write(initializedLine, to: transport)
    }

    /// `config/read` for `cwd`: whether the user's own config records this very folder as trusted.
    private static func trusted(
        _ cwd: String, id: Int64, _ transport: any AgentTransport, _ lines: inout UsageProbeLines
    ) async throws(UsageProbeFailure) -> Bool {
        try await send(.configRead(cwd: cwd), id: id, transport)
        return CodexTrust.recordsTrust(cwd: cwd, configRead: try await reply(to: id, &lines))
    }

    private static func send(_ method: CodexMethod, id: Int64, _ transport: any AgentTransport) async throws(UsageProbeFailure) {
        try await UsageProbeRun.write(try line(.request(id: .number(id), method)), to: transport)
    }

    /// `message` as one line; one that cannot be encoded is never written.
    static func line(_ message: JSONRPCMessage) throws(UsageProbeFailure) -> Data {
        guard let line = message.encoded() else { throw .writeFailed }
        return line
    }

    /// The result of request `id`; notifications and other lines are passed over, within the
    /// probe's line budget.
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
