import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

let testKey = "sk-ant-test-0123456789"

/// A key provider whose key can be changed.
final class FakeKeys: APIKeyProvider, Sendable {
    private let key: Mutex<(value: String?, uses: Int?)>

    /// With `uses`, the key is returned that many times, then nil.
    init(_ key: String? = testKey, uses: Int? = nil) {
        self.key = Mutex((key, uses))
    }

    func set(_ newKey: String?) {
        key.withLock { $0 = (newKey, nil) }
    }

    func apiKey() async -> String? {
        key.withLock { state in
            guard let uses = state.uses else { return state.value }
            state.uses = uses - 1
            return uses > 0 ? state.value : nil
        }
    }
}

/// One recorded HTTP request.
struct RecordedRequest: Sendable {
    let url: URL
    let body: Data
    let headers: [String: String]

    var json: JSONValue { try! JSONDecoder().decode(JSONValue.self, from: body) }
    var text: String { String(decoding: body, as: UTF8.self) }
}

/// Answers Messages API requests from a script and records them. With `hold`, each request
/// waits until `release()` is called.
final class FakeHTTP: HTTPExchanging, Sendable {
    enum Reply: Sendable {
        case reply(HTTPReply)
        case fail
    }

    private struct State {
        var replies: [Reply] = []
        var requests: [RecordedRequest] = []
        var held = 0
        var releases = 0
    }

    private let state = Mutex(State())
    private let hold: Bool

    init(_ replies: [Reply] = [], hold: Bool = false) {
        state.withLock { $0.replies = replies }
        self.hold = hold
    }

    func enqueue(_ replies: Reply...) {
        state.withLock { $0.replies += replies }
    }

    var requests: [RecordedRequest] { state.withLock { $0.requests } }
    var held: Int { state.withLock { $0.held } }

    func release(_ count: Int = 1) {
        state.withLock { $0.releases += count }
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply {
        let ticket: Int = state.withLock {
            $0.requests.append(RecordedRequest(url: url, body: body, headers: headers))
            $0.held += 1
            return $0.held
        }
        if hold {
            while state.withLock({ $0.releases < ticket }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let next: Reply? = state.withLock { $0.replies.isEmpty ? nil : $0.replies.removeFirst() }
        switch next ?? .reply(Responses.text("default answer")) {
        case .reply(let reply): return reply
        case .fail: throw URLError(.timedOut)
        }
    }
}

/// Messages API response bodies.
enum Responses {
    static func body(_ value: JSONValue) -> Data {
        try! JSONEncoder().encode(value)
    }

    static func usage(input: Double = 1000, output: Double = 100) -> JSONValue {
        .object(["input_tokens": .number(input), "output_tokens": .number(output)])
    }

    static func message(_ content: [JSONValue], stop: String, usage: JSONValue = usage()) -> HTTPReply {
        HTTPReply(status: 200, body: body(.object([
            "type": .string("message"), "role": .string("assistant"), "content": .array(content),
            "stop_reason": .string(stop), "usage": usage,
        ])))
    }

    static func text(_ text: String, usage: JSONValue = usage()) -> HTTPReply {
        message([.object(["type": .string("text"), "text": .string(text)])], stop: "end_turn", usage: usage)
    }

    static func toolUse(_ name: String, _ input: JSONValue, id: String = "toolu_1") -> HTTPReply {
        message([.object(["type": .string("tool_use"), "id": .string(id), "name": .string(name), "input": input])],
                stop: "tool_use")
    }

    static func ideas(_ items: [JSONValue]) -> HTTPReply {
        toolUse(SupervisorTools.submitIdeas, .object(["ideas": .array(items)]))
    }

    static func idea(_ title: String, kind: String = "idea", prompt: JSONValue = .string("Add tests for the parser")) -> JSONValue {
        .object([
            "kind": .string(kind), "title": .string(title), "rationale": .string("Because **reasons**."),
            "proposedPrompt": prompt, "businessLogic": .bool(false),
        ])
    }

    static func error(_ status: Int, type: String = "api_error", message: String = "nope") -> HTTPReply {
        HTTPReply(status: status, body: body(.object([
            "type": .string("error"), "error": .object(["type": .string(type), "message": .string(message)]),
        ])))
    }
}

/// A process runner answering git calls with canned output and recording them.
final class SupervisorFakeGit: ProcessRunning, Sendable {
    private let calls = Mutex<[[String]]>([])
    private let respond: @Sendable ([String]) -> ProcessResult

    init(respond: @escaping @Sendable ([String]) -> ProcessResult = SupervisorFakeGit.standard) {
        self.respond = respond
    }

    var recorded: [[String]] { calls.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        // What `HardenedGit` asks first is answered here and not recorded.
        if let answer = GitPreflight.answer(args) { return answer }
        calls.withLock { $0.append([executable.path] + args) }
        return respond(args)
    }

    static let sha = String(repeating: "ab", count: 20)

    @Sendable static func standard(_ args: [String]) -> ProcessResult {
        let out: String
        if args.contains("--abbrev-ref") {
            out = "main\n"
        } else if args.contains("rev-parse") {
            out = sha + "\n"
        } else {
            out = "abc1234 2026-11-27 feat: first\ndef5678 2026-11-26 fix: second\n"
        }
        return ProcessResult(status: 0, stdout: Data(out.utf8), stderr: Data())
    }
}

/// A temporary project directory with a few files.
struct TempProject {
    let base: URL
    let root: URL

    init(name: String = "demo") throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-sup-" + UUID().uuidString.prefix(8))
        root = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try write("README.md", "# Demo\nA demo project.\n")
        try write("src/main.swift", "let answer = 42\nprint(answer)\n")
    }

    func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    var info: ProjectInfo { ProjectInfo(name: root.lastPathComponent, path: root.path) }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

/// A fixed calendar (UTC, Gregorian) and dates in it.
enum TestCalendar {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
}

/// Logged lines, shared by reference.
final class SupervisorLogs: Sendable {
    /// A value behind a lock, shared by reference.
    final class Box<Value: Sendable>: Sendable {
        private let value: Mutex<Value>

        init(_ initial: Value) {
            value = Mutex(initial)
        }

        func withLock<T>(_ body: (inout Value) -> T) -> T {
            value.withLock { body(&$0) }
        }
    }

    private let lines = Box<[String]>([])

    func withLock<T>(_ body: (inout [String]) -> T) -> T {
        lines.withLock(body)
    }
}

/// A supervisor service on an in-memory store with fakes everywhere.
struct ServiceHarness {
    let service: SupervisorService
    let store: Store
    let http: FakeHTTP
    let keys: FakeKeys
    let git: SupervisorFakeGit
    let project: TempProject
    let clock: TestDate
    let logs = SupervisorLogs()
    /// A temporary, empty home folder: no service under test is ever given the real one.
    var home: URL { project.base.appendingPathComponent("home") }

    init(
        http: FakeHTTP = FakeHTTP(), keys: FakeKeys = FakeKeys(),
        budget: SupervisorBudgetConfig = SupervisorBudgetConfig(billingDay: 1),
        git: SupervisorFakeGit = SupervisorFakeGit(), store: Store? = nil, projects: [ProjectInfo]? = nil,
        timeline: @escaping @Sendable (String) async -> [String] = { _ in [] }
    ) throws {
        project = try TempProject()
        self.store = try store ?? Store(path: ":memory:")
        self.http = http
        self.keys = keys
        self.git = git
        clock = TestDate()
        let clock = clock
        let listed = projects ?? [project.info]
        let logs = logs
        try FileManager.default.createDirectory(at: project.base.appendingPathComponent("home"), withIntermediateDirectories: true)
        service = SupervisorService(
            store: self.store, keys: keys, budget: budget, projects: { listed }, timeline: timeline, runner: git, git: .fake,
            http: http, clock: { clock.now }, calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } },
            home: project.base.appendingPathComponent("home").path)
    }

    var path: String { project.root.path }

    func cleanup() {
        project.cleanup()
    }
}

func withService(
    http: FakeHTTP = FakeHTTP(), keys: FakeKeys = FakeKeys(),
    budget: SupervisorBudgetConfig = SupervisorBudgetConfig(billingDay: 1),
    git: SupervisorFakeGit = SupervisorFakeGit(),
    timeline: @escaping @Sendable (String) async -> [String] = { _ in [] },
    _ body: (ServiceHarness) async throws -> Void
) async throws {
    let harness = try ServiceHarness(http: http, keys: keys, budget: budget, git: git, timeline: timeline)
    defer { harness.cleanup() }
    try await body(harness)
}

/// Collects what an outbox yields.
final class OutboxRecorder: Sendable {
    let outbox: ClientOutbox
    private let received = SupervisorLogs.Box<[ServerMessage]>([])
    private let task: Task<Void, Never>

    init(_ outbox: ClientOutbox = ClientOutbox()) {
        self.outbox = outbox
        let received = received
        task = Task {
            for await message in outbox.messages {
                received.withLock { $0.append(message) }
            }
        }
    }

    var messages: [ServerMessage] { received.withLock { $0 } }

    @discardableResult
    func waitFor(_ predicate: @Sendable @escaping ([ServerMessage]) -> Bool) async -> Bool {
        await eventually { predicate(self.messages) }
    }

    func stop() {
        outbox.finish()
        task.cancel()
    }
}

extension ServerMessage {
    /// The text of an error, plain or structured.
    var errorText: String? {
        switch self {
        case .error(let text): text
        case .failure(let error): error.message
        default: nil
        }
    }

    /// The subject of a structured error.
    var errorSubject: HostErrorSubject? {
        if case .failure(let error) = self { return error.subject }
        return nil
    }

    var projectStateValue: ProjectSupervisorState? {
        if case .projectState(let state) = self { return state }
        return nil
    }

    var budgetValue: SupervisorBudget? {
        if case .supervisorBudget(let budget) = self { return budget }
        return nil
    }

    var ideaValue: SupervisorIdea? {
        if case .ideaUpdated(let idea) = self { return idea }
        return nil
    }

    var threadValue: ThreadMessage? {
        if case .threadMessage(let message) = self { return message }
        return nil
    }

    var summaryValue: ProjectSummary? {
        if case .projectSummary(let summary) = self { return summary }
        return nil
    }
}

extension JSONValue {
    /// The names of a request's tools, in order; empty when it offers none.
    var toolNames: [String] {
        guard case .array(let tools)? = self["tools"] else { return [] }
        return tools.compactMap { $0["name"]?.stringValue }
    }

    /// The tools of a chat that has no project to read: the app's read tools, nothing else.
    static let appToolNames = [
        "list_projects", "list_sessions", "list_decisions", "get_usage", "list_artifacts", "read_session_timeline",
    ]
    static let housekeepingReads = ["disk_overview", "disk_usage", "ai_leftovers"]
    /// A session's changes, diff and artifacts (the pull request needs a project).
    static let sessionWorkReads = ["session_changes", "session_diff", "read_artifact"]
    static let crossProjectReads = ["search_projects", "read_project_file"]
    /// The supervisor's reads of its own records, then its suggestions feed (the last group);
    /// `list_ideas` only when the run has a project.
    static let selfReads = ["read_decision", "read_summary", "supervisor_budget", "list_suggestions"]
    static let selfReadsWithProject = ["read_decision", "list_ideas", "read_summary", "supervisor_budget", "list_suggestions"]
    /// A session's live state and activity, and the agents' CLIs (the `sessions` group), offered
    /// between the supervisor's own records and its suggestions feed.
    static let liveSessionReads = ["session_state", "session_activity", "agent_status"]
    /// The Studio's health and sessions' ports (the `studio` group), offered after the
    /// decision review proposal and before the suggestions feed.
    static let studioReads = ["studio_health", "session_ports"]
    /// `selfReads` and `selfReadsWithProject` with the live session reads and the Studio reads in their place.
    static let selfAndSessionReads = Array(selfReads.dropLast()) + liveSessionReads + studioReads + ["list_suggestions"]
    static let selfAndSessionReadsWithProject = Array(selfReadsWithProject.dropLast()) + liveSessionReads + studioReads + ["list_suggestions"]
    /// The memory proposals, offered to a project thread and the panel (A6 draws their cards).
    static let memoryProposals = ["propose_note", "propose_note_retire"]
    /// The supervisor panel without a project: the app, the disk, the clean-up proposal, listed projects' files,
    /// its own records, the live session reads, the decision review proposal, the Studio reads, the board and
    /// its plan proposal, and the memory proposals.
    static let panelToolNames = appToolNames + housekeepingReads + ["propose_cleanup"] + crossProjectReads + sessionWorkReads
        + selfReads.dropLast() + liveSessionReads + ["propose_session_control", "propose_decision_review"] + studioReads + ["list_suggestions"]
        + planTools + memoryProposals + followTools
    /// The board's read and the plan proposal (A6 draws its card).
    static let planTools = ["read_board", "propose_plan"]
    /// The delegation tools, offered to a project thread (A6 draws their cards).
    static let delegationTools = ["propose_session", "propose_sessions", "propose_grant"]
    /// What a session's checks say, whether a checkout is ready to ship and what needs the user.
    static let followTools = ["session_checks", "ship_readiness", "attention"]
}

/// The registry as the older tests call it: the tools of a run that has a project, and one
/// call's text with whether it was an error.
extension SupervisorTools {
    static func definitions(for kind: SupervisorRunKind) -> [JSONValue] {
        let files = ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory()))
        return registry.definitions(in: ToolContext(kind: kind, files: files, allowsProposals: true))
    }

    static func execute(_ name: String, input: JSONValue, files: ProjectFiles?, remaining: inout Int) async
        -> (text: String, isError: Bool)
    {
        let context = ToolContext(kind: .chat, files: files, allowsProposals: true)
        var allowance = RunAllowance(bytes: remaining)
        defer { remaining = allowance.bytes }
        switch await registry.call(name, input: input, context: context, allowance: &allowance) {
        case .text(let text): return (text, false)
        case .refused(let reason): return (reason, true)
        case .proposal: return ("proposal", false)
        }
    }
}
