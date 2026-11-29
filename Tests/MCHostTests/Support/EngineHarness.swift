import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A process runner that answers tmux calls from a closure and records every call.
final class ScriptedRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var recordedInputs: [Data?] = []
    private let respond: @Sendable ([String]) -> ProcessResult

    init(respond: @escaping @Sendable ([String]) -> ProcessResult = { _ in ProcessResult(status: 0, stdout: Data(), stderr: Data()) }) {
        self.respond = respond
    }

    /// Arguments of every call, without the leading `-L <server>`.
    var calls: [[String]] {
        lock.withLock { recorded }
    }

    /// The stdin of every call, in the same order as `calls`.
    var inputs: [Data?] {
        lock.withLock { recordedInputs }
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let trimmed = Array(args.dropFirst(2))
        lock.withLock {
            recorded.append(trimmed)
            recordedInputs.append(stdin)
        }
        return respond(trimmed)
    }
}

/// A runner that runs nothing: every command "is not there". What an engine in a test gets
/// for git, so that no test runs a real process by leaving an argument out.
struct NoProcessRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        ProcessResult(status: 127, stdout: Data(), stderr: Data("not run in tests".utf8))
    }
}

extension GitService {
    /// A git service that runs nothing.
    static func none(hostRoot: URL) -> GitService {
        GitService(hostRoot: hostRoot, tools: .none, reader: NoProcessRunner(), writer: NoProcessRunner())
    }
}

extension ChangeReview {
    /// A change review that runs nothing.
    static let none = ChangeReview(tools: .none, runner: NoProcessRunner())
}

/// Records ntfy posts.
final class PostRecorder: HTTPPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []

    var posted: [String] {
        lock.withLock { bodies }
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int {
        lock.withLock { bodies.append(String(decoding: body, as: UTF8.self)) }
        return 200
    }
}

/// A settable clock.
final class TestDate: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

    var now: Date { value.withLock { $0 } }

    func advance(by seconds: TimeInterval) {
        value.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

/// Collects everything a subscription stream yields.
final class StreamRecorder: Sendable {
    private final class Storage: Sendable {
        let state = Mutex<(messages: [ServerMessage], finished: Bool)>(([], false))
    }

    private let storage = Storage()
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<ServerMessage>) {
        let storage = storage
        task = Task {
            for await message in stream {
                storage.state.withLock { $0.messages.append(message) }
            }
            storage.state.withLock { $0.finished = true }
        }
    }

    func cancel() { task.cancel() }

    var messages: [ServerMessage] { storage.state.withLock { $0.messages } }
    var finished: Bool { storage.state.withLock { $0.finished } }

    var events: [HostEvent] {
        messages.compactMap { message in
            if case .event(_, let event) = message { return event }
            return nil
        }
    }

    /// Waits until `predicate` holds for the recorded events, up to about 5 s.
    @discardableResult
    func waitFor(_ predicate: @Sendable ([HostEvent]) -> Bool) async -> Bool {
        await eventually { predicate(self.events) }
    }

    func waitUntilFinished() async -> Bool {
        await eventually { self.finished }
    }
}

/// `NSTemporaryDirectory()` with symlinks resolved by `realpath` (`/private/var/…`).
func realTemporaryDirectory() -> String {
    guard let resolved = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Polls `condition` until it holds. Bounded by polls (at least a minute of sleeping), not by
/// a deadline: a busy machine stretches every poll, so the wait grows with the load instead
/// of running out because of it. A condition that holds returns at once.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<6_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// One engine wired to an in-memory store, a scripted agent runtime (`ScriptedRuntime`: no
/// process ever runs), a fake tmux, a recording ntfy poster and a temporary root holding the
/// settings directory and one scanned project, `demo`.
///
/// Without `scripts`, every agent completes its handshake and then takes any input in
/// silence (`DriveScripts.idle`). Session ids count up from `DriveScripts.sessionId(1)`,
/// which is the `SESSION` a script names by default.
struct EngineHarness {
    let engine: HostEngine
    let store: Store
    let runner: ScriptedRunner
    let poster: PostRecorder
    let clock: TestDate
    let paths: HostPaths
    let base: URL
    let projectPath: String
    let config: HostConfig
    let hookBinary = URL(fileURLWithPath: "/opt/mc/bin/mc-hook")
    /// What the scripted runtime made: launch specs, transports, stops.
    let recorder: Recorder
    let timeline: TimelineService?
    /// The stub agents of the sessions it started, when it was made with a pool (`withHarness`).
    let agents: StubPool
    var project: String { projectPath }
    /// The latest scripted transport.
    var transport: ScriptedTransport? { recorder.transport }

    init(
        eventsKept: Int = HostEngine.defaultEventsKept,
        ntfyEnabled: Bool = true,
        respond: @escaping @Sendable ([String]) -> ProcessResult = { _ in ProcessResult(status: 0, stdout: Data(), stderr: Data()) },
        log: @escaping @Sendable (String) -> Void = { _ in },
        sessionPath: @escaping @Sendable () async -> String? = { nil },
        dialogTiming: DialogTiming = EngineHarness.quietDialogs,
        timeline: TimelineService? = nil,
        codexPath: String? = nil,
        git: ((URL) -> GitService)? = nil,
        alsoProjects: [String] = [],
        legacyProjects: [String]? = nil,
        review: ChangeReview = .none,
        scripts: [String: AgentScript] = DriveScripts.idle,
        drivers: [AgentKind: ScriptedRuntime.Driver] = DriveScripts.drivers,
        orphanProbe: OrphanReaper.Probe = DriveScripts.probe,
        runtime given: AgentRuntime? = nil,
        home agentHome: String? = nil,
        agents: StubPool? = nil,
        rules: RuleEngine = RuleEngine(home: HostEngine.noHome),
        tmuxSocket: TmuxSocketProbe = .assumeLive
    ) throws {
        self.agents = agents ?? StubPool()
        // Resolved (/private/var/…) because the scanner reports resolved paths.
        base = URL(fileURLWithPath: realTemporaryDirectory())
            .appendingPathComponent("mc-eng-" + UUID().uuidString.prefix(8))
        let projects = base.appendingPathComponent("projects")
        let demo = projects.appendingPathComponent("demo")
        try FileManager.default.createDirectory(
            at: demo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        projectPath = demo.path
        paths = HostPaths(root: base.appendingPathComponent("root"))
        try paths.prepare()
        store = try Store(path: ":memory:")
        runner = ScriptedRunner(respond: respond)
        poster = PostRecorder()
        clock = TestDate()
        var config = HostConfig(
            projectRoots: [projects.path],
            ntfy: NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "mc-topic", enabled: ntfyEnabled),
            claudePath: "/opt/claude/bin/claude",
            tmuxPath: "/opt/homebrew/bin/tmux",
            codexPath: codexPath,
            // A config from before explicit projects (P1), migrated on first scan: the
            // projects folder and `legacyProjects` (under `base`) as single-project sources.
            explicitProjects: legacyProjects == nil ? true : nil
        )
        if let legacyProjects {
            let base = base
            let sources = legacyProjects.map { ProjectSource(path: base.appendingPathComponent($0).path, kind: .project) }
            config.projectRoots += sources.map(\.path)
            config.projectSourceDetails = sources.isEmpty ? nil : sources
        } else {
            config = config.addingProjects([demo.path] + alsoProjects.map { projects.appendingPathComponent($0).path })
        }
        self.config = config
        self.timeline = timeline
        let clock = clock
        // Drivers measure their deadlines on a clock that moves; the engine's stands still.
        let (runtime, recorder) = ScriptedRuntime.runtime(
            scripts: scripts, clock: { Date() }, drivers: agents?.drivers ?? drivers)
        self.recorder = recorder
        let ids = Mutex(0)
        let home = base.appendingPathComponent("home").path
        engine = HostEngine(
            store: store,
            rules: rules,
            tmux: TmuxController(
                runner: runner, tmux: URL(fileURLWithPath: config.tmuxPath), server: "mc-fake", sleep: { _ in },
                socket: tmuxSocket),
            notifier: ntfyEnabled ? NtfyNotifier(config: config.ntfy, http: poster, log: { _ in }) : nil,
            paths: paths,
            config: config,
            hookBinary: hookBinary,
            clock: { clock.now },
            eventsKept: eventsKept,
            log: log,
            sessionPath: sessionPath,
            dialogTiming: dialogTiming,
            timeline: timeline,
            // No git runs unless the test brings its own service (and opts in to real processes).
            gitTools: .none, hookProcesses: FakeHookProcesses(), git: git?(paths.root) ?? .none(hostRoot: paths.root),
            review: review,
            home: agentHome,
            runtime: given ?? runtime,
            agentEnvironment: { ["HOME": home, "PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "never-passed-on"] },
            orphanProbe: orphanProbe,
            newSessionId: {
                ids.withLock { count in
                    count += 1
                    return DriveScripts.sessionId(count)
                }
            }
        )
    }

    /// A started engine whose agents replay `scripts`, with a timeline to read back.
    init(
        scripts: [String: AgentScript], drivers: [AgentKind: ScriptedRuntime.Driver] = DriveScripts.drivers,
        orphanProbe: OrphanReaper.Probe = DriveScripts.probe, log: @escaping @Sendable (String) -> Void = { _ in },
        rules: RuleEngine = RuleEngine(home: HostEngine.noHome)
    ) async throws {
        try self.init(
            log: log, timeline: DriveScripts.timeline(), codexPath: "/opt/codex/bin/codex", scripts: scripts,
            drivers: drivers, orphanProbe: orphanProbe, rules: rules)
        try await engine.start()
    }

    /// An engine started after `cause` over a store that already holds `sessions`.
    init(
        restoring sessions: [SessionInfo], cause: RestartCause, scripts: [String: AgentScript] = DriveScripts.idle,
        drivers: [AgentKind: ScriptedRuntime.Driver] = DriveScripts.drivers, orphanProbe: OrphanReaper.Probe = DriveScripts.probe,
        home: String? = nil, prepare: (EngineHarness) throws -> Void = { _ in }
    ) async throws {
        try self.init(
            timeline: DriveScripts.timeline(), codexPath: "/opt/codex/bin/codex", scripts: scripts, drivers: drivers,
            orphanProbe: orphanProbe, home: home)
        for session in sessions {
            try store.upsert(session.inProject(projectPath))
        }
        try prepare(self)
        try await engine.start(after: cause)
    }

    /// A session as the terminal engine started one: stored without a drive, announced, and
    /// its launch watched for dialogs. For the tests of what is left of that engine; nothing
    /// in the app makes such a session any more.
    func startInTerminal(prompt: String? = nil, mode: PermissionMode = .rules, agent: AgentKind = .claude) async -> [ServerMessage] {
        let id = UUID().uuidString.lowercased()
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: "demo", id: id), projectPath: projectPath, status: .working,
            lastActivity: clock.now, task: prompt, agent: agent, permissionMode: mode)
        do {
            try store.upsert(session)
            try await engine.emit(.sessionUpdated(session))
        } catch {
            return [.error("could not store the session")]
        }
        await engine.watchLaunch(of: session)
        return []
    }

    func sessions() async -> [SessionInfo] {
        (try? store.sessions()) ?? []
    }

    func status(_ id: String) async -> SessionStatus? {
        await sessions().first { $0.id == id }?.status
    }

    func pendingDecisions() async -> [DecisionRecord] {
        (try? store.pendingDecisions()) ?? []
    }

    /// The session's conversation as a client that starts watching now is sent it.
    func timelineItems(_ id: String) async -> [TimelineItem] {
        guard let timeline, let session = await sessions().first(where: { $0.id == id }) else { return [] }
        let watcher = TimelineRecorder()
        await timeline.watch(session, after: nil, client: watcher.client)
        await timeline.unwatch(sessionId: id, clientId: watcher.id)
        return watcher.messages.flatMap { message -> [TimelineItem] in
            guard case .timeline(_, let items, _) = message else { return [] }
            return items
        }
    }

    func timelineIds(_ id: String) async -> [String] {
        await timelineItems(id).map(\.id)
    }

    /// The real git, for a suite about it (which opts in with `.realProcesses`).
    static func realGit(_ root: URL) -> GitService {
        GitService(hostRoot: root, tools: GitFixture.tools())
    }

    /// No looks at starting sessions, so tests that do not cover dialogs see no extra calls.
    static let quietDialogs = DialogTiming(pollInterval: .milliseconds(1), launchPolls: 0, stallAfter: 10)

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }

    /// A folder under the harness, with a `.git` folder when `git`; its path.
    @discardableResult
    func makeFolder(_ relative: String, git: Bool = false) throws -> String {
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: git ? url.appendingPathComponent(".git") : url, withIntermediateDirectories: true)
        return url.path
    }

    /// A known session `s-1` in `demo`, stored directly.
    @discardableResult
    func addSession(id: String = "s-1", status: SessionStatus = .working, agent: AgentKind = .claude) throws -> SessionInfo {
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: "demo", id: id), projectPath: projectPath,
            status: status, lastActivity: clock.now, task: nil, agent: agent)
        try store.upsert(session)
        return session
    }

    func event(_ kind: HookKind, session: String = "s-1", payload: [String: JSONValue] = [:]) -> HookEnvelope {
        HookEnvelope(kind: kind, sessionId: session, requestId: UUID(), payload: .object(payload))
    }

    /// `remote` subscribes as a laptop behind `mc-relay` does.
    func subscribe(remote: Bool = false) async -> StreamRecorder {
        StreamRecorder(await engine.subscribe(from: nil, remote: remote))
    }

    func session(_ id: String = "s-1") throws -> SessionInfo? {
        try store.sessions().first { $0.id == id }
    }

    /// Makes every write to `table` fail, to exercise store error paths.
    func breakTable(_ table: String) throws {
        try store.rawDatabase.execute(
            "CREATE TRIGGER fail_\(table) BEFORE INSERT ON \(table) BEGIN SELECT RAISE(ABORT, 'broken'); END")
    }

    func breakUpdates(_ table: String) throws {
        try store.rawDatabase.execute(
            "CREATE TRIGGER fail_update_\(table) BEFORE UPDATE ON \(table) BEGIN SELECT RAISE(ABORT, 'broken'); END")
    }
}

extension HostEvent {
    var createdDecision: DecisionRecord? {
        if case .decisionCreated(let record) = self { return record }
        return nil
    }

    var resolvedDecision: DecisionRecord? {
        if case .decisionResolved(let record) = self { return record }
        return nil
    }

    var updatedSession: SessionInfo? {
        if case .sessionUpdated(let session) = self { return session }
        return nil
    }

    var isSnapshot: Bool {
        if case .snapshot = self { return true }
        return false
    }
}

// MARK: - Engine test helpers

func withHarness(
    eventsKept: Int = HostEngine.defaultEventsKept,
    ntfyEnabled: Bool = true,
    respond: @escaping @Sendable ([String]) -> ProcessResult = { _ in ProcessResult(status: 0, stdout: Data(), stderr: Data()) },
    realGit: Bool = false,
    _ body: (EngineHarness) async throws -> Void
) async throws {
    let service: ((URL) -> GitService)? = realGit ? { EngineHarness.realGit($0) } : nil
    let harness = try EngineHarness(
        eventsKept: eventsKept, ntfyEnabled: ntfyEnabled, respond: respond, git: service,
        review: realGit ? ChangeReview(tools: GitFixture.tools()) : .none, agents: StubPool())
    defer { harness.cleanup() }
    try await body(harness)
}

/// Has the stub agent of a session ask `request` and waits until its decision is pending.
/// Without `session`, a session is started for it (in `demo`, with a stub agent). The task
/// is what that agent is then told about the request. For a harness made with a `StubPool`.
func pendingRequest(
    _ h: EngineHarness, _ recorder: StreamRecorder? = nil, request: ApprovalRequest = Asked.tool(id: UUID().uuidString),
    session: String? = nil
) async throws -> (Task<AgentVerdict, Never>, DecisionRecord) {
    let sessionId: String
    if let session {
        sessionId = session
    } else {
        sessionId = try await h.start()
    }
    let stub = try #require(h.agents.agent(of: sessionId))
    let before = Set(await h.pendingDecisions().map(\.id))
    stub.emit(.approval(request))
    #expect(await eventually { await h.pendingDecisions().contains { !before.contains($0.id) } })
    let record = try #require(await h.pendingDecisions().first { !before.contains($0.id) })
    return (stub.verdict(for: request.id), record)
}

func storedEventCount(_ store: Store) throws -> Int {
    try store.events(after: 0).count
}
