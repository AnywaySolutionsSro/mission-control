import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// An engine with started sessions whose agents are stubs: a test emits a request as the
/// agent would, and reads back what the engine answered. No process runs, and nothing
/// outside the harness's temporary folder is touched.
struct ApprovalRig {
    let h: EngineHarness
    let stubs: [StubAgent]
    let ids: [String]
    let events: StreamRecorder
    let lines = DriveLog()

    var stub: StubAgent { stubs[0] }
    var id: String { ids[0] }
    var engine: HostEngine { h.engine }

    init(
        sessions count: Int = 1, agent: AgentKind = .claude, mode: PermissionMode = .rules, ntfyEnabled: Bool = true
    ) async throws {
        let stubs = (0..<count).map { _ in StubAgent() }
        h = try EngineHarness(
            ntfyEnabled: ntfyEnabled, log: lines.sink, timeline: DriveScripts.timeline(), codexPath: "/opt/codex/bin/codex",
            scripts: [:], drivers: StubDrivers(stubs).drivers)
        try await h.engine.start()
        self.stubs = stubs
        events = await h.subscribe()
        var ids: [String] = []
        for _ in stubs { ids.append(try await h.start(agent: agent, mode: mode)) }
        self.ids = ids
    }

    func finish() {
        events.cancel()
        h.cleanup()
    }

    /// Emits `request` as the agent of session `index` and returns the pending decision it became.
    func ask(_ request: ApprovalRequest, session index: Int = 0) async throws -> DecisionRecord {
        let before = Set(await h.pendingDecisions().map(\.id))
        stubs[index].emit(.approval(request))
        #expect(await eventually { await h.pendingDecisions().contains { !before.contains($0.id) } })
        return try #require(await h.pendingDecisions().first { !before.contains($0.id) })
    }

    /// Emits a request the rules answer at once and returns its record.
    func answered(_ request: ApprovalRequest, session index: Int = 0) async throws -> DecisionRecord {
        let before = stubs[index].calls.answers.count
        stubs[index].emit(.approval(request))
        #expect(await eventually { stubs[index].calls.answers.count > before })
        return try #require(try h.store.recentResolved(limit: 1).first)
    }

    func decide(
        _ record: DecisionRecord, _ verdict: Verdict, message: String? = nil, scope: DecisionScope? = nil,
        form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil
    ) async -> [ServerMessage] {
        await engine.handle(.decide(id: record.id, verdict: verdict, message: message, scope: scope, form: form, switchMode: switchMode))
    }

    func stored(_ record: DecisionRecord) throws -> DecisionRecord {
        try #require(try h.store.decision(id: record.id))
    }

    /// What a refused decide of a still-pending `record` answers: the error, then the record.
    func refused(_ record: DecisionRecord, _ text: String) async -> [ServerMessage] {
        [.error(text), .event(seq: await engine.lastSeq, .decisionResolved(record))]
    }
}

/// Requests as the drivers make them.
enum Asked {
    static func tool(
        _ name: String = "Bash", _ input: JSONValue = ["command": "git push origin main"], id: String = "r1",
        cwd: String? = nil, sessionScope: Bool = false, escalate: Bool = false, readable: Bool = true
    ) -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: id), kind: .tool(name: name, input: input), toolUseId: nil, cwd: cwd,
            offersSessionScope: sessionScope, alwaysEscalate: escalate, readable: readable,
            sessionRule: sessionScope ? sessionRule : nil, digest: "digest-of-" + id)
    }

    /// What "for this session" adds in these requests, and the note a card then carries.
    static let sessionRule = "Bash(npm test:*)"
    static let sessionNote = ApprovalBroker.sessionNotePrefix + sessionRule

    static func bash(_ command: String, id: String = "r1", cwd: String? = nil, sessionScope: Bool = false) -> ApprovalRequest {
        tool("Bash", ["command": .string(command)], id: id, cwd: cwd, sessionScope: sessionScope)
    }

    static let colors = QuestionPrompt(items: [
        QuestionItem(
            question: "Which color?", header: "Color",
            options: [
                QuestionOption(label: "blue", description: "Like the sky", recommended: false),
                QuestionOption(label: "red", description: nil, recommended: false),
            ], multiSelect: false),
    ])

    static func question(_ prompt: QuestionPrompt? = colors, id: String = "q1", readable: Bool = true) -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: id), kind: .question(prompt, raw: ["questions": []]), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: readable)
    }

    static func plan(_ text: String = "1. Add the test\n2. Make it pass", id: String = "p1", readable: Bool = true) -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: id), kind: .plan(text: text, raw: ["plan": .string(text)]), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: readable)
    }

    static let nameForm = FormPrompt(
        message: "Who are you?", fields: [FormField(key: "name", label: "Name", kind: .text, required: true)], url: nil)

    static func form(_ form: FormPrompt? = nameForm, server: String = "docs", id: String = "e1") -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: id),
            kind: .elicitation(server: server, message: form?.message ?? "", form: form, url: nil), toolUseId: nil,
            cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true)
    }
}
