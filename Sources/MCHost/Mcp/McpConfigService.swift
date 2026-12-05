import Foundation
import MCProtocol
import Synchronization

/// Where and how an agent's CLI runs for MCP management: its program, the folder (the
/// project, or the host's own empty folder for the user's servers) and the scrubbed
/// environment the agents get (`AgentEnvironment.scrubbed`), which also tells the CLI it does
/// not run inside another agent.
struct McpCli: Sendable, Equatable {
    let agent: AgentKind
    let executable: URL
    let directory: URL
    let environment: [String: String]
}

/// A previewed change, held under its token until it is confirmed or expires. It holds the
/// user's secret values; it is never logged and never sent.
struct PendingMcpChange: Sendable {
    let preview: McpChangePreview
    let change: McpChange
}

/// MCP server management through the agents' own CLIs: listing, previews with single-use
/// tokens, and running a confirmed change.
///
/// - Nothing runs without a preview the user saw and confirmed; a token runs once, before it
///   expires, and only the commands its preview showed.
/// - Every run is bounded in time and output (`HookProcessRunning`: the whole process group
///   is killed at the timeout, which also ends the servers `claude mcp list` starts to check).
/// - Logs name the agent, the step and the exit status, never an argument, input or output.
final class McpConfigService: Sendable {
    static let previewLifetime: TimeInterval = 5 * 60
    static let maxPending = 16
    static let listTimeout: Duration = .seconds(60)
    static let changeTimeout: Duration = .seconds(30)
    /// How many `claude mcp get` run at once: each one starts the server to check it.
    static let parallelReads = 4

    static let expired = "That preview has expired. Preview the change again."
    static let unreadableList = "The agent's list of MCP servers could not be read."
    static let didNotRun = "The agent's CLI did not finish, so the change may or may not have been made. Read the list again."

    let runner: any HookProcessRunning
    let clock: @Sendable () -> Date
    let log: @Sendable (String) -> Void
    private let pending = Mutex<[UUID: PendingMcpChange]>([:])
    /// Per agent, the last change's turn (`serialized`).
    private let tails = Mutex<[AgentKind: Task<Void, Never>]>([:])

    init(runner: any HookProcessRunning, clock: @escaping @Sendable () -> Date, log: @escaping @Sendable (String) -> Void) {
        self.runner = runner
        self.clock = clock
        self.log = log
    }

    // MARK: Listing

    /// Every server `cli`'s agent has where it runs, with the details `get` gives (Claude), or
    /// a failure in the host's words.
    func list(_ cli: McpCli) async -> Result<[McpServerDetails], McpListFailure> {
        let output = await run(cli, McpCommandBuilder.listArgs(cli.agent), input: nil, timeout: Self.listTimeout, step: "list")
        guard let output, output.status == 0 else { return .failure(.unreadable) }
        switch cli.agent {
        case .codex:
            guard let servers = McpListReader.codexList(output.stdout) else { return .failure(.unreadable) }
            return .success(servers)
        case .claude:
            return .success(await withDetails(McpListReader.claudeList(output.stdout), cli))
        case .unknown:
            return .failure(.unreadable)
        }
    }

    /// Each listed Claude server with what `claude mcp get` says of it (its scope above all).
    /// A server `get` cannot show (awaiting approval, or a name the CLI would not take back)
    /// stays as listed.
    private func withDetails(_ listed: [McpServerDetails], _ cli: McpCli) async -> [McpServerDetails] {
        var found: [Int: McpServerDetails] = [:]
        let wanted = listed.enumerated().filter { $0.element.state != .pending && McpValidation.isServerName($0.element.name, agent: .claude) }
        for batch in stride(from: 0, to: wanted.count, by: Self.parallelReads) {
            await withTaskGroup(of: (Int, McpServerDetails?).self) { group in
                for (index, server) in wanted[batch..<min(batch + Self.parallelReads, wanted.count)] {
                    group.addTask { (index, await self.details(server.name, cli)) }
                }
                for await (index, details) in group {
                    found[index] = details
                }
            }
        }
        return listed.enumerated().map { index, server in
            guard var details = found[index] else { return server }
            // The list's status is newer than nothing, and `get` checked it again.
            if details.transport == .unknown { details.transport = server.transport }
            return details
        }
    }

    /// One server as `get` shows it, values included; nil when it cannot be read.
    func details(_ name: String, _ cli: McpCli) async -> McpServerDetails? {
        let args = McpCommandBuilder.getArgs(name, agent: cli.agent)
        guard let output = await run(cli, args, input: nil, timeout: Self.listTimeout, step: "get"), output.status == 0 else { return nil }
        return cli.agent == .codex ? McpListReader.codexGet(output.stdout, name: name) : McpListReader.claudeGet(output.stdout, name: name)
    }

    // MARK: Previews

    /// Holds `change` under a new token and returns what it will run, masked. The oldest
    /// preview is dropped when `maxPending` are held.
    func preview(_ change: McpChange, cli: McpCli, projectPath: String?) -> McpChangePreview {
        let invocations = McpCommandBuilder.steps(change, agent: cli.agent).map { McpCommandBuilder.invocation($0, agent: cli.agent) }
        let now = clock()
        let preview = McpChangePreview(
            token: UUID(), agent: cli.agent, projectPath: projectPath, change: change, directory: cli.directory.path,
            commands: invocations.map(\.shown), input: invocations.compactMap(\.shownInput).first,
            expiresAt: now.addingTimeInterval(Self.previewLifetime))
        pending.withLock { held in
            held = held.filter { $0.value.preview.expiresAt > now }
            if held.count >= Self.maxPending, let oldest = held.min(by: { $0.value.preview.expiresAt < $1.value.preview.expiresAt }) {
                held[oldest.key] = nil
            }
            held[preview.token] = PendingMcpChange(preview: preview, change: change)
        }
        return preview
    }

    /// The preview held under `token`, without using it up: what a proof must sign.
    func held(_ token: UUID) -> McpChangePreview? {
        let now = clock()
        return pending.withLock { $0[token] }.flatMap { $0.preview.expiresAt > now ? $0.preview : nil }
    }

    /// Takes the change held under `token`: once only, and only before it expires.
    func redeem(_ token: UUID) -> PendingMcpChange? {
        let now = clock()
        guard let taken = pending.withLock({ $0.removeValue(forKey: token) }), taken.preview.expiresAt > now else { return nil }
        return taken
    }

    /// Forgets the preview held under `token` (the user cancelled it), and its secrets.
    func discard(_ token: UUID) {
        _ = pending.withLock { $0.removeValue(forKey: token) }
    }

    /// Forgets every preview past its time (the engine's maintenance calls it).
    func purgeExpired() {
        let now = clock()
        pending.withLock { held in held = held.filter { $0.value.preview.expiresAt > now } }
    }

    // MARK: Running

    /// Runs `body` after every change of `agent` that came before it: two changes of one
    /// agent never run their CLI steps at the same time, whatever the engine does meanwhile.
    func serialized<Value: Sendable>(_ agent: AgentKind, _ body: @escaping @Sendable () async -> Value) async -> Value {
        let mine = tails.withLock { tails in
            let previous = tails[agent]
            let mine = Task {
                await previous?.value
                return await body()
            }
            tails[agent] = Task { _ = await mine.value }
            return mine
        }
        return await mine.value
    }

    /// Runs `change`'s steps in order and stops at the first that fails. When an edit removed
    /// the server and adding it again failed, the server is put back from `original` (what
    /// the CLI showed before the change) and the outcome said. What the CLI said comes back
    /// with every secret value masked, cleaned and cut.
    func apply(_ change: McpChange, original: McpServerDetails?, cli: McpCli) async -> (succeeded: Bool, message: String) {
        let steps = McpCommandBuilder.steps(change, agent: cli.agent)
        let secrets = Self.secrets(of: change) + (original?.secrets ?? [])
        for (index, step) in steps.enumerated() {
            guard let failure = await failure(of: McpCommandBuilder.invocation(step, agent: cli.agent), cli, step: step, secrets: secrets)
            else { continue }
            guard index > 0 else { return (false, failure) }
            return (false, await afterPartial(steps[0], failure: failure, original: original, cli: cli, secrets: secrets))
        }
        return (true, Self.doneText(change))
    }

    /// Nil when the step ran and the CLI said yes; otherwise what went wrong, masked.
    private func failure(of invocation: McpInvocation, _ cli: McpCli, step: McpCommandBuilder.Step, secrets: [String]) async -> String? {
        let output = await run(cli, invocation.args, input: invocation.input, timeout: Self.changeTimeout, step: Self.word(step))
        guard let output else { return Self.didNotRun }
        guard output.status != 0 else { return nil }
        let said = Self.said(output, masking: secrets)
        return said.isEmpty ? Self.refusedChange : said
    }

    /// The first step ran, a later one failed: say what is done, and put a removed server back.
    private func afterPartial(
        _ first: McpCommandBuilder.Step, failure: String, original: McpServerDetails?, cli: McpCli, secrets: [String]
    ) async -> String {
        switch first {
        case .add(let spec):
            return "Added " + spec.name + ", but removing the old server failed: " + failure
        case .remove(let name, _) where failure == Self.didNotRun:
            // The add may have run: putting the old server back could make two of it.
            return "Removed " + name + "; the new server may not have been added (the agent's CLI did not finish). "
                + "Read the list again; if it is missing, enter its values again."
        case .remove(let name, _):
            let lost = "Removed " + name + "; adding it again failed (" + failure + "): enter its values again."
            guard let spec = original?.restoreSpec else { return lost }
            let restore = McpCommandBuilder.invocation(.add(spec), agent: cli.agent)
            guard await self.failure(of: restore, cli, step: .add(spec), secrets: secrets) == nil else {
                return lost + " Putting the old server back failed too."
            }
            let check = original?.argsFromText == true ? " Check its arguments: they were read back from text." : ""
            return "Adding " + name + " again failed (" + failure + "). The old server was put back as the agent showed it." + check
        }
    }

    /// Runs the CLI once; nil when it could not start or did not end in time.
    private func run(_ cli: McpCli, _ args: [String], input: Data?, timeout: Duration, step: String) async -> HookProcessOutput? {
        let call = HookProcessCall(
            executable: cli.executable, args: args, stdin: input ?? Data(), environment: cli.environment, cwd: cli.directory)
        let output = await runner.run(call, timeout: timeout, maxOutputBytes: McpListReader.maxOutputBytes)
        log("host: mcp \(cli.agent.rawValue) \(step) ended \(output.status.map(String.init) ?? (output.timedOut ? "timed out" : "unstarted"))")
        return output.status == nil ? nil : output
    }
}

/// An edit kept a value the server does not have now.
struct McpKeptValueMissing: Error, Equatable {
    let name: String

    var message: String { "The current value of " + name + " could not be read. Enter it again." }
}

/// Why a list could not be had.
enum McpListFailure: Error, Equatable {
    case unreadable
}
