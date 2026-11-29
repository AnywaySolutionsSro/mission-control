import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A process runner for the agent CLIs: answers by the full command line (executable
/// first) and records every call. Unknown command lines exit 127.
final class CLIRunner: ProcessRunning, @unchecked Sendable {
    private let state = Mutex<(answers: [[String]: ProcessResult], calls: [[String]], throwing: Set<[String]>)>(
        ([:], [], []))

    func answer(_ command: [String], _ result: ProcessResult) {
        state.withLock { $0.answers[command] = result }
    }

    func fail(_ command: [String]) {
        state.withLock { _ = $0.throwing.insert(command) }
    }

    var calls: [[String]] { state.withLock { $0.calls } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let command = [executable.path] + args
        let (answer, throwing) = state.withLock { state -> (ProcessResult?, Bool) in
            state.calls.append(command)
            return (state.answers[command], state.throwing.contains(command))
        }
        if throwing { throw ProcessRunnerError.timedOut }
        return answer ?? .ok(status: 127)
    }
}

/// A tmux fake whose answers can change during a test: a pane screen per session name
/// (an agent at its prompt unless set), the live sessions, and the pane-dead flag. Records
/// every call without `-L <server>`.
final class FakeTmux: ProcessRunning, @unchecked Sendable {
    /// A pane either agent would show at rest: Codex's composer line, Claude's mode footer.
    static let idle = "› \n  ⏸ manual mode on\n"

    private let state = Mutex<(screens: [String: [String]], live: Set<String>, dead: Bool, calls: [[String]], failing: Set<String>)>(
        ([:], [], true, [], []))

    /// Successive screens of a session; the last one repeats.
    func screens(_ name: String, _ screens: [String]) {
        state.withLock { $0.screens[name] = screens }
    }

    func setLive(_ names: Set<String>) { state.withLock { $0.live = names } }
    /// With it, `new-session -s NAME` makes NAME live and `kill-session -t =NAME` ends it.
    func tracksWindows() { tracking.withLock { $0 = true } }
    private let tracking = Mutex(false)
    func setDead(_ dead: Bool) { state.withLock { $0.dead = dead } }
    /// Calls whose first argument is `verb` fail.
    func failing(_ verb: String) { state.withLock { _ = $0.failing.insert(verb) } }

    var calls: [[String]] { state.withLock { $0.calls } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let trimmed = Array(args.dropFirst(2))
        let tracks = tracking.withLock { $0 }
        return state.withLock { state in
            state.calls.append(trimmed)
            let verb = trimmed.first ?? ""
            if state.failing.contains(verb) { return ProcessResult.ok(status: 1, stderr: "failed") }
            if tracks { Self.track(trimmed, live: &state.live) }
            switch verb {
            case "capture-pane":
                let target = trimmed[trimmed.firstIndex(of: "-t")! + 1].dropFirst().dropLast()
                var screens = state.screens[String(target)] ?? [Self.idle]
                let screen = screens.removeFirst()
                state.screens[String(target)] = screens.isEmpty ? [screen] : screens
                return ProcessResult.ok(screen)
            case "list-sessions":
                return ProcessResult.ok(state.live.sorted().joined(separator: "\n"))
            case "display-message":
                return ProcessResult.ok(state.dead ? "1\n" : "0\n")
            default:
                return ProcessResult.ok()
            }
        }
    }
}

extension FakeTmux {
    /// What a started or killed window does to the live list.
    static func track(_ args: [String], live: inout Set<String>) {
        if args.first == "new-session", let at = args.firstIndex(of: "-s"), at + 1 < args.count {
            live.insert(args[at + 1])
        } else if args.first == "kill-session", let at = args.firstIndex(of: "-t"), at + 1 < args.count {
            live.remove(String(args[at + 1].drop { $0 == "=" }))
        }
    }
}

extension ProcessResult {
    static func ok(_ stdout: String = "", status: Int32 = 0, stderr: String = "") -> ProcessResult {
        ProcessResult(status: status, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
    }
}

/// A settable text shared with closures.
final class SharedText: Sendable {
    private let value: Mutex<String?>
    init(_ text: String?) { value = Mutex(text) }
    var text: String? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

enum Fake {
    static let claude = "/opt/claude/bin/claude"
    static let claudeId = "0f8e2c1a-6b1d-4c4e-9a37-5d2f1e8b7c90"
    static let codexThread = "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5b"
    static let modelsJSON = #"[{"slug":"gpt-6.2-sol","visibility":"list","supported_reasoning_levels":["low","medium","high"],"default_reasoning_level":"medium"}]"#
}

/// An engine with agent lifecycle services wired to fakes: agent CLIs (`cli`), the sessions'
/// tmux (`tmux`, which Claude's sign-in window is on too), the updater (`updater`) and the agent
/// runtime (scripted idle agents unless `runtime` is given, e.g. for the Codex sign-in's
/// app-server) with `environment` added to the agents' environment, plus a
/// temporary home with `~/.local/bin/codex` and one scanned project, `demo`.
struct LifecycleHarness {
    let engine: HostEngine
    let store: Store
    let tmux: FakeTmux
    let cli: CLIRunner
    let updater: CLIRunner
    let clock: TestDate
    let paths: HostPaths
    let base: URL
    let home: String
    let projectPath: String
    let codex: String
    let hookBinary = URL(fileURLWithPath: "/opt/mc/bin/mc-hook")
    let versionFile: SharedText
    /// What the scripted agent runtime made: launch specs and transports.
    let recorder: Recorder

    init(
        defaults: (AgentKind?, AgentDefaults?, AgentDefaults?) = (nil, nil, nil),
        timing: LifecycleTiming = LifecycleHarness.fastTiming,
        codexLaunch: @escaping @Sendable (CodexLaunchRequest) throws -> [String]? = LifecycleHarness.codexLaunch,
        updateRunner: (any ProcessRunning)? = nil,
        codexInstalled: Bool = true,
        claudeInstalled: Bool = true,
        runtime given: AgentRuntime? = nil,
        environment extra: [String: String] = [:],
        drivers givenDrivers: [AgentKind: ScriptedRuntime.Driver]? = nil
    ) throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-lc-" + UUID().uuidString.prefix(8))
        let projects = base.appendingPathComponent("projects")
        let demo = projects.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: demo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        projectPath = demo.path
        home = base.appendingPathComponent("home").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        codex = home + "/.local/bin/codex"
        paths = HostPaths(root: base.appendingPathComponent("root"))
        try paths.prepare()
        store = try Store(path: ":memory:")
        tmux = FakeTmux()
        cli = CLIRunner()
        updater = CLIRunner()
        clock = TestDate()
        versionFile = SharedText(#"{"latest_version":"0.173.0"}"#)
        Self.answerHealthy(cli, codex: codex)
        let codex = codex
        let versionFile = versionFile
        let config = HostConfig(
            projectRoots: [projects.path], ntfy: NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "t", enabled: false),
            claudePath: Fake.claude, tmuxPath: "/opt/homebrew/bin/tmux",
            defaultAgent: defaults.0, claudeDefaults: defaults.1, codexDefaults: defaults.2
        ).addingProjects([demo.path])
        let environment = AgentInventory.Environment(
            home: home, isExecutable: { (claudeInstalled && $0 == Fake.claude) || (codexInstalled && $0 == codex) },
            readFile: { path, _ in path.hasSuffix("/.codex/version.json") ? versionFile.text.map { Data($0.utf8) } : nil })
        let lifecycle = AgentLifecycle(
            inventory: AgentInventory(runner: cli, environment: environment, configured: [.claude: Fake.claude]),
            login: LoginCoordinator(),
            conversations: ConversationIndex(home: home), updateRunner: updateRunner ?? updater, home: home, timing: timing,
            sleep: { try await Task.sleep(for: $0) }, codexLaunch: codexLaunch)
        let clock = clock
        // Agents complete their handshake and then take any input in silence; no process runs.
        var drivers = DriveScripts.drivers
        drivers[.codex] = StubDrivers((0..<8).map { _ in StubAgent() }).drivers[.codex]
        if let givenDrivers { drivers = givenDrivers }
        let (scripted, recorder) = ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: drivers)
        self.recorder = recorder
        let agentHome = base.appendingPathComponent("agent-home").path
        engine = HostEngine(
            store: store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: tmux, tmux: URL(fileURLWithPath: "/t"), server: "mc-fake", sleep: { _ in }),
            notifier: nil, paths: paths, config: config, hookBinary: hookBinary, clock: { clock.now },
            dialogTiming: EngineHarness.quietDialogs, gitTools: .none, hookProcesses: FakeHookProcesses(), lifecycle: lifecycle, git: .none(hostRoot: paths.root), review: ChangeReview.none,
            runtime: given ?? scripted,
            agentEnvironment: { extra.merging(["HOME": agentHome, "PATH": "/usr/bin:/bin"]) { _, fixed in fixed } },
            orphanProbe: DriveScripts.probe)
    }

    static let fastTiming = LifecycleTiming(
        inventoryInterval: 60, exitPoll: .milliseconds(1), exitPolls: 3, loginPoll: .milliseconds(1), loginPolls: 5,
        settle: .milliseconds(1))

    @Sendable static func codexLaunch(_ request: CodexLaunchRequest) throws -> [String]? {
        [request.codexPath, "--cd", request.projectPath, "--sandbox", "workspace-write", "-c", "hooks.Stop=[]"]
    }

    static func answerHealthy(_ cli: CLIRunner, codex: String) {
        cli.answer([Fake.claude, "--version"], .ok("2.1.332 (Claude Code)\n"))
        cli.answer([Fake.claude, "auth", "status", "--json"],
                   .ok(#"{"loggedIn":true,"email":"me@example.com","loginExpiresAt":"2026-12-16T09:40:57.522Z"}"#))
        cli.answer([codex, "--version"], .ok("codex-cli 0.172.0\n"))
        cli.answer([codex, "login", "status"], .ok("Logged in using ChatGPT"))
        cli.answer([codex, "debug", "models"], .ok(Fake.modelsJSON))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }

    /// A stored session (Claude by default) with its launch row. A Codex session has
    /// reported a hook already, unless `hooked` is false: before its first hook the host
    /// types nothing into it.
    @discardableResult
    func addSession(
        id: String = Fake.claudeId, agent: AgentKind = .claude, status: SessionStatus = .idle,
        launch: SessionLaunch? = nil, hooked: Bool = true
    ) async throws -> SessionInfo {
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: "demo", id: id), projectPath: projectPath, status: status,
            lastActivity: clock.now, task: nil, agent: agent)
        try store.upsert(session)
        try store.saveLaunch(launch ?? SessionLaunch(sessionId: id, conversationId: id))
        if hooked { await engine.noteHook(from: id) }
        return session
    }

    /// The calls that type `text` into a session at its prompt: a look at the screen first.
    static func typed(_ name: String, _ text: String) -> [[String]] {
        [
            ["capture-pane", "-p", "-t", "=\(name):"], ["send-keys", "-t", "=\(name):", "-l", "--", text],
            ["send-keys", "-t", "=\(name):", "Enter"],
        ]
    }

    func subscribe() async -> StreamRecorder {
        StreamRecorder(await engine.subscribe(from: nil))
    }

    func launch(_ id: String = Fake.claudeId) throws -> SessionLaunch? {
        try store.launch(sessionId: id)
    }
}

func withLifecycle(
    defaults: (AgentKind?, AgentDefaults?, AgentDefaults?) = (nil, nil, nil),
    timing: LifecycleTiming = LifecycleHarness.fastTiming,
    codexLaunch: @escaping @Sendable (CodexLaunchRequest) throws -> [String]? = LifecycleHarness.codexLaunch,
    updateRunner: (any ProcessRunning)? = nil,
    codexInstalled: Bool = true,
    drivers: [AgentKind: ScriptedRuntime.Driver]? = nil,
    _ body: (LifecycleHarness) async throws -> Void
) async throws {
    let harness = try LifecycleHarness(
        defaults: defaults, timing: timing, codexLaunch: codexLaunch, updateRunner: updateRunner,
        codexInstalled: codexInstalled, drivers: drivers)
    defer { harness.cleanup() }
    try await body(harness)
}

extension StreamRecorder {
    /// Waits until a non-event message matches.
    @discardableResult
    func waitForMessage(_ predicate: @escaping @Sendable (ServerMessage) -> Bool) async -> Bool {
        await eventually { self.messages.contains(where: predicate) }
    }
}

/// A runner whose calls wait until `open()`.
final class GateRunner: ProcessRunning, @unchecked Sendable {
    private let gate = AsyncStream<Void>.makeStream()
    private let started = Mutex(0)

    var calls: Int { started.withLock { $0 } }

    func open() { gate.continuation.yield() }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        started.withLock { $0 += 1 }
        for await _ in gate.stream { break }
        return .ok()
    }
}

/// A runner that runs `action` on every call and succeeds.
final class ActionRunner: ProcessRunning, @unchecked Sendable {
    private let action: @Sendable () -> Void
    init(_ action: @escaping @Sendable () -> Void) { self.action = action }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        action()
        return .ok()
    }
}
