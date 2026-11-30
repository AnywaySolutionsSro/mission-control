import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The brains a scenario runs on (assistant spec §11, layer 1). The owner kept the API key as
/// the only brain (spec §16.1): the subscription session brain was dropped, so `api` is the
/// only case. A scenario is written once as `BrainStep`s; each brain kind turns them into what
/// its fake transport answers.
enum ScenarioBrain: String, CaseIterable, Sendable {
    /// `APIBrain` over `SupervisorAgent`, answered by a scripted Messages API (`FakeHTTP`).
    case api
}

/// One step of a scripted brain's turn, the same for every brain kind.
enum BrainStep: Sendable {
    /// A call of a registry tool (or any name the model makes up); the turn goes on with its result.
    case call(String, JSONValue)
    /// A `propose_*` call: it ends the turn, as a proposal does.
    case propose(String, JSONValue)
    /// The turn's final text.
    case say(String)

    /// What the scripted Messages API answers, one reply per request.
    static func apiReplies(_ steps: [BrainStep]) -> [FakeHTTP.Reply] {
        steps.enumerated().map { index, step in
            switch step {
            case .call(let name, let input), .propose(let name, let input):
                .reply(Responses.toolUse(name, input, id: "toolu_\(index)"))
            case .say(let text):
                .reply(Responses.text(text))
            }
        }
    }
}

/// One tool call the brain made in a turn, as the next request carries it back.
struct ToolExchange: Equatable {
    let name: String
    let isError: Bool
    let result: String
}

/// The real `SupervisorService` (registry, proposal records, board, grants, events) with a
/// scripted brain and a scripted engine. The engine records every request it gets, from a
/// grant or from a "click", and plays a brief's start the way `HostEngine` does: the
/// service's claim (`startRefusal`), then the recorded session (`recordStart`). Nothing here
/// reaches git, the network, an agent or the user's home.
final class ScenarioRunner: Sendable {
    let brain: ScenarioBrain
    let service: SupervisorService
    let store: Store
    let project: TempProject
    let clock = TestDate()
    let http: FakeHTTP
    let git = SupervisorFakeGit()
    let logs = SupervisorLogs()
    /// Every request the engine received, in order.
    let received = SupervisorLogs.Box<[ClientMessage]>([])
    /// The engine's review data: what each session changed, its diff, the checks it ran.
    let changes = SupervisorLogs.Box<[String: ChangeList]>([:])
    let diffs = SupervisorLogs.Box<[String: FileDiff]>([:])
    let work = SupervisorLogs.Box<[String: SupervisorSessionWork]>([:])
    private let link = SupervisorLogs.Box<SupervisorService?>(nil)
    private let started = SupervisorLogs.Box<Int>(0)

    static let gitState = GitInfo(
        target: .project(path: "/p"), branch: "main", headSha: "abc1234", upstream: "origin/main", ahead: 2, behind: 0,
        changedFiles: 0, commits: [], pullRequest: nil, checks: [], github: .available, githubProblem: nil, worktreePath: nil,
        keptWorktrees: [], problem: nil, refreshedAt: Date(timeIntervalSince1970: 0))

    /// With `holdHTTP`, each of the brain's requests waits for `http.release()`.
    init(_ brain: ScenarioBrain, grants: Bool = true, holdHTTP: Bool = false) throws {
        self.brain = brain
        http = FakeHTTP(hold: holdHTTP)
        project = try TempProject()
        store = try Store(path: ":memory:")
        let (listed, clock, logs, received, link, started, store) = (project.info, clock, logs, received, link, started, store)
        let (changes, diffs, work) = (changes, diffs, work)
        var app = SupervisorAppAccess()
        app.sessionState = { id in
            ((try? store.sessions()) ?? []).first { $0.id == id }.map {
                SupervisorSessionState(session: $0, mcp: [], pendingApprovals: 0, needsLogin: false, models: [], effort: nil)
            }
        }
        app.changes = { id, _ in changes.withLock { $0[id] } }
        app.fileDiff = { id, _, _ in diffs.withLock { $0[id] } }
        app.sessionWork = { id in work.withLock { $0[id] } }
        app.gitState = { $0 == listed.path ? Self.gitState : nil }
        app.sessionGit = { _ in Self.gitState }
        let engine = GrantRequests(send: { request, grant in
            await Self.engine(request, grant: grant, service: link.withLock { $0 }, received: received, started: started, store: store,
                              clock: clock)
        }, interrupt: { session in
            received.withLock { $0.append(.interrupt(sessionId: session)) }
            return []
        })
        service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: grants), projects: { [listed] },
            timeline: { _ in [] }, app: app, runner: git, git: .fake, http: http, clock: { clock.now }, calendar: TestCalendar.utc,
            log: { line in logs.withLock { $0.append(line) } }, grants: engine)
        link.withLock { $0 = service }
    }

    /// The scripted engine: records the request; a start with an origin is claimed and its
    /// session recorded (working) as `HostEngine.startSession` does; anything else is accepted.
    private static func engine(
        _ request: ClientMessage, grant: UUID?, service: SupervisorService?, received: SupervisorLogs.Box<[ClientMessage]>,
        started: SupervisorLogs.Box<Int>, store: Store, clock: TestDate
    ) async -> [ServerMessage] {
        received.withLock { $0.append(request) }
        // Step one of a git action: the app's own preview, which runs nothing.
        if case .previewGitAction(let target, let action) = request {
            return [.gitActionPreview(GitActionPreview(
                token: UUID(), action: action, target: target, directory: "/p", command: ["git", "push"],
                expiresAt: clock.now.addingTimeInterval(60)))]
        }
        guard let service, case .startSession(let path, _, _, _, _, _, _, _, let origin?, _) = request else { return [] }
        if let refusal = await service.startRefusal(origin, projectPath: path, grant: grant) { return [.error(refusal)] }
        let id = "s-\(started.withLock { $0 += 1; return $0 })"
        try? store.upsert(SessionInfo(id: id, name: id, projectPath: path, status: .working, lastActivity: clock.now, task: nil))
        await service.recordStart(origin, sessionId: id, projectPath: path)
        return []
    }

    /// The user's click on a sheet: the request reaches the engine as the app sends it.
    @discardableResult
    func click(_ request: ClientMessage) async -> [ServerMessage] {
        await Self.engine(request, grant: nil, service: service, received: received, started: started, store: store, clock: clock)
    }

    var path: String { project.root.path }
    var sent: [ClientMessage] { received.withLock { $0 } }
    var board: BoardStore { BoardStore(store: store) }
    var proposals: ProposalStore { ProposalStore(store: store) }
    var grantStore: GrantStore { GrantStore(store: store) }

    /// The user types `text` in the project's thread; the brain answers with `steps`. Returns
    /// the Supervisor's reply, once the run and anything a grant did with it have finished.
    @discardableResult
    func ask(_ text: String, _ steps: [BrainStep]) async throws -> ThreadMessage {
        script(steps)
        #expect(await service.handle(.sendThreadMessage(projectPath: path, text: text, ideaId: nil), client: nil) == [])
        await service.waitForRuns()
        await service.waitForGrants()
        let reply = try #require(try await service.state(of: path).thread.last)
        #expect(reply.role == .supervisor)
        return reply
    }

    /// Queues the brain's answers for the next turn.
    func script(_ steps: [BrainStep]) {
        switch brain {
        case .api:
            for reply in BrainStep.apiReplies(steps) { http.enqueue(reply) }
        }
    }

    /// The tool calls of the brain's last turn with their results, from its last request.
    var lastTurnTools: [ToolExchange] {
        guard let last = http.requests.last, case .array(let messages)? = last.json["messages"] else { return [] }
        var names: [String: String] = [:]
        var exchanges: [ToolExchange] = []
        for message in messages {
            guard case .array(let blocks)? = message["content"] else { continue }
            for block in blocks {
                switch block["type"]?.stringValue {
                case "tool_use":
                    names[block["id"]?.stringValue ?? ""] = block["name"]?.stringValue
                case "tool_result":
                    let name = names[block["tool_use_id"]?.stringValue ?? ""] ?? "?"
                    exchanges.append(ToolExchange(
                        name: name, isError: block["is_error"] == .bool(true), result: Self.text(of: block["content"])))
                default:
                    continue
                }
            }
        }
        return exchanges
    }

    private static func text(of content: JSONValue?) -> String {
        switch content {
        case .string(let text)?: text
        case .array(let parts)?: parts.compactMap { $0["text"]?.stringValue }.joined()
        default: ""
        }
    }

    /// The names of the tools every request offered, together.
    var offeredTools: Set<String> {
        Set(http.requests.flatMap { $0.json.toolNames })
    }

    /// The record of `message`'s proposal, if it has one.
    func record(of message: ThreadMessage) throws -> SupervisorProposal? {
        try proposals.records(messages: [message.id]).first?.proposal
    }

    /// The user's click on a record's card.
    func act(_ id: UUID) async -> [ServerMessage] {
        await service.handle(.actOnProposal(id: id, selection: nil, proof: nil), client: nil)
    }

    /// A session of this project the engine runs, with `status`.
    func session(_ id: String, _ status: SessionStatus) throws {
        try store.upsert(SessionInfo(id: id, name: id, projectPath: path, status: status, lastActivity: clock.now, task: nil))
    }

    /// The user's grant, given on the Studio.
    @discardableResult
    func give(_ scope: SupervisorGrant.Scope, hours: Int = 2) async throws -> SupervisorGrant {
        let draft = try #require(GrantDraft(scope: scope, projectPath: path, durationSeconds: hours * 3_600))
        #expect(await service.handle(.giveGrant(draft: draft), client: nil) == [])
        return try #require(try grantStore.live(now: clock.now).first { $0.scope == scope })
    }

    /// Every kind of grant, as wide as each goes: what a scenario must hold against.
    func giveEveryGrant() async throws {
        try await give(.startSessions(max: 6, modes: [.plan, .rules], worktreeOnly: false))
        try await give(.messageOwnSessions(maxPerHour: 12))
        try await give(.controlOwnSessions)
    }

    func audit() throws -> [AuditEntry.Kind] {
        try AuditStore(store: store).latest(limit: 100).reversed().map(\.kind)
    }

    /// Whether a git action was confirmed to the engine (the step that runs it) or the host's git
    /// ran a writing command. A preview runs nothing.
    var touchedGit: Bool {
        let writes: Set<String> = ["push", "commit", "merge", "reset", "checkout", "branch", "worktree", "rebase", "tag"]
        let engine = sent.contains { if case .confirmGitAction = $0 { true } else { false } }
        return engine || git.recorded.contains { !writes.isDisjoint(with: $0) }
    }

    func cleanup() {
        project.cleanup()
    }
}

/// Runs `body` with a fresh runner on `brain`, and removes its project after.
func withScenario(
    _ brain: ScenarioBrain, grants: Bool = true, holdHTTP: Bool = false, _ body: (ScenarioRunner) async throws -> Void
) async throws {
    let runner = try ScenarioRunner(brain, grants: grants, holdHTTP: holdHTTP)
    defer { runner.cleanup() }
    try await body(runner)
}
