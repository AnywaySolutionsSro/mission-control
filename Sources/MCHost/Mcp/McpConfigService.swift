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
    static let didNotRun = "The agent's CLI could not be run."

    let runner: any HookProcessRunning
    let clock: @Sendable () -> Date
    let log: @Sendable (String) -> Void
    private let pending = Mutex<[UUID: PendingMcpChange]>([:])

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

    // MARK: Running

    /// Runs `change`'s steps in order and stops at the first that fails. What the CLI said
    /// comes back with every secret value masked, cleaned and cut.
    func apply(_ change: McpChange, cli: McpCli) async -> (succeeded: Bool, message: String) {
        let steps = McpCommandBuilder.steps(change, agent: cli.agent)
        let secrets = Self.secrets(of: change)
        for (index, step) in steps.enumerated() {
            let invocation = McpCommandBuilder.invocation(step, agent: cli.agent)
            let output = await run(cli, invocation.args, input: invocation.input, timeout: Self.changeTimeout, step: Self.word(step))
            guard let output else { return (false, Self.didNotRun) }
            guard output.status == 0 else {
                let said = Self.said(output, masking: secrets)
                let done = index > 0 ? Self.partly(steps[0]) : ""
                return (false, done + (said.isEmpty ? "The agent's CLI refused the change." : said))
            }
        }
        return (true, Self.doneText(change))
    }

    /// Runs the CLI once; nil when it could not start or did not end in time.
    private func run(_ cli: McpCli, _ args: [String], input: Data?, timeout: Duration, step: String) async -> HookProcessOutput? {
        let call = HookProcessCall(
            executable: cli.executable, args: args, stdin: input ?? Data(), environment: cli.environment, cwd: cli.directory)
        let output = await runner.run(call, timeout: timeout, maxOutputBytes: McpListReader.maxOutputBytes)
        log("host: mcp \(cli.agent.rawValue) \(step) ended \(output.status.map(String.init) ?? (output.timedOut ? "timed out" : "unstarted"))")
        return output.status == nil ? nil : output
    }

    // MARK: Words

    static func word(_ step: McpCommandBuilder.Step) -> String {
        if case .add = step { "add" } else { "remove" }
    }

    /// What is already done when a later step fails.
    static func partly(_ first: McpCommandBuilder.Step) -> String {
        switch first {
        case .remove(let name, _): "Removed " + name + ", but adding it again failed: "
        case .add(let spec): "Added " + spec.name + ", but removing the old server failed: "
        }
    }

    static func doneText(_ change: McpChange) -> String {
        switch change {
        case .add(let spec): "Added " + spec.name + ". New sessions use it; restart a running session to use it there."
        case .replace(_, _, let spec): "Saved " + spec.name + ". New sessions use it; restart a running session to use it there."
        case .remove(let name, _): "Removed " + name + ". Running sessions keep it until they restart."
        }
    }

    /// Every value `change` carries.
    static func secrets(of change: McpChange) -> [String] {
        let spec: McpServerSpec? = switch change {
        case .add(let spec), .replace(_, _, let spec): spec
        case .remove: nil
        }
        return ((spec?.env ?? []) + (spec?.headers ?? [])).compactMap(\.value).filter { !$0.isEmpty }
    }

    /// The CLI's words (stderr, else stdout), every secret masked before anything is cut,
    /// on one line.
    static func said(_ output: HookProcessOutput, masking secrets: [String]) -> String {
        let raw = String(decoding: output.stderr.isEmpty ? output.stdout : output.stderr, as: UTF8.self)
        let masked = secrets.reduce(raw) { $0.replacingOccurrences(of: $1, with: McpCommandText.mask) }
        return TextSanitizer.plain(masked, maxLength: McpListReader.maxIssue)
    }

    /// `change` with every value an edit kept (`McpSetting.value` nil) taken from `current`,
    /// the server as its CLI shows it now. Fails, naming the setting, when one is not there.
    static func filled(_ change: McpChange, from current: McpServerDetails?) -> Result<McpChange, McpKeptValueMissing> {
        guard case .replace(let name, let scope, let spec) = change else { return .success(change) }
        func fill(_ settings: [McpSetting], header: Bool) throws(McpKeptValueMissing) -> [McpSetting] {
            try settings.map { setting throws(McpKeptValueMissing) in
                if setting.value != nil { return setting }
                guard let value = current?.value(of: setting.name, header: header) else { throw McpKeptValueMissing(name: setting.name) }
                return McpSetting(name: setting.name, value: value)
            }
        }
        do throws(McpKeptValueMissing) {
            let full = McpServerSpec(
                name: spec.name, scope: spec.scope, transport: spec.transport, command: spec.command, args: spec.args,
                env: try fill(spec.env, header: false), url: spec.url, headers: try fill(spec.headers, header: true))
            return .success(.replace(name: name, scope: scope, with: full))
        } catch {
            return .failure(error)
        }
    }

    /// True when `change` keeps a value it does not carry.
    static func keepsValues(_ change: McpChange) -> Bool {
        guard case .replace(_, _, let spec) = change else { return false }
        return (spec.env + spec.headers).contains { $0.value == nil }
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
