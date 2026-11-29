import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `propose_session_control`: the supervisor proposes one control of a session, checked
/// against the session's live state. It never sends anything to the session.
@Suite(.timeLimit(.minutes(1))) struct SessionControlToolTests {
    // MARK: Fixtures

    static func session(
        _ id: String, _ status: SessionStatus, drive: SessionDrive? = .structured, project: String = "/p/demo",
        model: String? = "sonnet", tasks: [BackgroundTaskInfo]? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: id, name: "demo-" + id, projectPath: project, status: status, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil, agent: .claude, model: model, backgroundTasks: tasks, title: "Login fix", drive: drive)
    }

    static let w = "s-working", i = "s-idle", t = "s-terminal", r = "s-interrupted", o = "s-other", x = "s-tmux"
    static let sessions = [
        session(w, .working, tasks: [BackgroundTaskInfo(id: "t1", kind: .shell, summary: "npm run dev")]),
        session(i, .idle), session(t, .working, drive: .terminal), session(r, .interrupted),
        session(o, .working, project: "/p/other"), session(x, .working, drive: nil),
        session("s-asking", .waitingOnMe),
    ]

    static func context(project: Bool = false, effort: String? = "high") -> ToolContext {
        var context = ToolContext(kind: .chat, allowsProposals: project, isProjectThread: project, allowsPanelProposals: !project)
        context.projectPath = "/p/demo"
        context.sessions = sessions
        context.app.sessionState = { id in
            sessions.first { $0.id == id }.map {
                SupervisorSessionState(
                    session: $0, mcp: [], pendingApprovals: 0, needsLogin: false, models: ["sonnet", "opus"], effort: effort)
            }
        }
        return context
    }

    func propose(_ fields: [String: JSONValue], _ context: ToolContext = SessionControlToolTests.context()) async
        -> Result<ThreadAction, ToolRefusal> {
        await SessionControlTools.propose(.object(fields), context)
    }

    func refused(_ message: String) -> Result<ThreadAction, ToolRefusal> {
        .failure(ToolRefusal(message))
    }

    var w: JSONValue { .string(Self.w) }
    var i: JSONValue { .string(Self.i) }

    // MARK: Proposals

    @Test func eachControlIsProposedWhenItsStateAllows() async {
        #expect(await propose(["sessionId": w, "control": "interrupt", "reason": "stuck"])
            == .success(.sessionControl(sessionId: Self.w, control: .interrupt, reason: "stuck")))
        #expect(await propose(["sessionId": "s-asking", "control": "interrupt", "reason": "stuck"])
            == .success(.sessionControl(sessionId: "s-asking", control: .interrupt, reason: "stuck")))
        #expect(await propose(["sessionId": i, "control": "compact", "instructions": "keep the plan", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.i, control: .compact(instructions: "keep the plan"), reason: "r")))
        #expect(await propose(["sessionId": i, "control": "compact", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.i, control: .compact(instructions: nil), reason: "r")))
        #expect(await propose(["sessionId": i, "control": "set_model", "model": "opus", "effort": "max", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.i, control: .setModel(model: "opus", effort: "max"), reason: "r")))
        #expect(await propose(["sessionId": i, "control": "set_model", "model": "opus", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.i, control: .setModel(model: "opus", effort: nil), reason: "r")))
        #expect(await propose(["sessionId": i, "control": "set_model", "effort": "low", "model": .null, "reason": "r"])
            == .success(.sessionControl(sessionId: Self.i, control: .setModel(model: nil, effort: "low"), reason: "r")))
        #expect(await propose(["sessionId": w, "control": "stop_task", "taskId": "t1", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.w, control: .stopTask(id: "t1"), reason: "r")))
        #expect(await propose(["sessionId": .string(Self.r), "control": "resume", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.r, control: .resume, reason: "r")))
    }

    @Test func aControlTheStateDoesNotAllowIsRefused() async {
        let noSession = refused("refused: no session of this project has that id")
        #expect(await propose(["sessionId": "ghost", "control": "interrupt", "reason": "r"]) == noSession)
        #expect(await propose(["sessionId": i, "control": "interrupt", "reason": "r"]) == refused("refused: that session is not working"))
        #expect(await propose(["sessionId": w, "control": "resume", "reason": "r"]) == refused("refused: that session was not interrupted"))
        let terminal = refused("refused: that session is open in a terminal")
        #expect(await propose(["sessionId": .string(Self.t), "control": "compact", "reason": "r"]) == terminal)
        // A terminal session is refused for every control.
        #expect(await propose(["sessionId": .string(Self.t), "control": "interrupt", "reason": "r"]) == terminal)
        #expect(await propose(["sessionId": .string(Self.x), "control": "compact", "reason": "r"])
            == refused("refused: that session cannot be compacted"))
        let unlisted = refused("refused: that model is not in the session's list (see session_state)")
        #expect(await propose(["sessionId": i, "control": "set_model", "model": "gpt-9", "reason": "r"]) == unlisted)
        let same = refused("refused: the session already uses that model and effort")
        #expect(await propose(["sessionId": i, "control": "set_model", "model": "sonnet", "reason": "r"]) == same)
        #expect(await propose(["sessionId": i, "control": "set_model", "model": "sonnet", "effort": "high", "reason": "r"]) == same)
        #expect(await propose(["sessionId": i, "control": "set_model", "effort": "high", "reason": "r"]) == same)
        let noTask = refused("refused: that session has no such background task")
        #expect(await propose(["sessionId": w, "control": "stop_task", "taskId": "gone", "reason": "r"]) == noTask)
        #expect(await propose(["sessionId": i, "control": "stop_task", "taskId": "t1", "reason": "r"]) == noTask)
        #expect(await propose(["sessionId": w, "control": "stop_task", "reason": "r"]) == noTask)
    }

    @Test func hostileValuesAreRefused() async {
        let noSession = refused("refused: no session of this project has that id")
        for id: JSONValue in ["", .string(Self.w + " "), .string("../" + Self.w), .number(1), .string(String(repeating: "s", count: 200))] {
            #expect(await propose(["sessionId": id, "control": "interrupt", "reason": "r"]) == noSession)
        }
        #expect(await propose(["control": "interrupt", "reason": "r"]) == noSession)
        let badControl = refused("refused: control is one of interrupt, compact, set_model, stop_task, resume")
        for control: JSONValue in ["end", "retire", "set_mode", "INTERRUPT", .number(1), .null] {
            #expect(await propose(["sessionId": w, "control": control, "reason": "r"]) == badControl)
        }
        let noChange = refused("refused: give a model, an effort or both")
        #expect(await propose(["sessionId": i, "control": "set_model", "reason": "r"]) == noChange)
        #expect(await propose(["sessionId": i, "control": "set_model", "model": "", "reason": "r"]) == noChange)
        #expect(await propose(["sessionId": i, "control": "set_model", "model": .number(1), "reason": "r"]) == noChange)
        let badEffort = refused("refused: an effort is one word such as low, medium or high")
        for effort: JSONValue in ["high; rm", "ＨＩＧＨ", .string(String(repeating: "e", count: 33)), "a b", "é"] {
            #expect(await propose(["sessionId": i, "control": "set_model", "effort": effort, "reason": "r"]) == badEffort)
        }
        #expect(await propose(["sessionId": w, "control": "stop_task", "taskId": .number(1), "reason": "r"])
            == refused("refused: that session has no such background task"))
        let badInstructions = refused("refused: instructions are text of at most 500 bytes")
        #expect(await propose(["sessionId": i, "control": "compact", "instructions": .number(1), "reason": "r"]) == badInstructions)
        #expect(await propose(["sessionId": i, "control": "compact", "instructions": .string(String(repeating: "a", count: 17_000)), "reason": "r"])
            == badInstructions)
        // A state the engine reports for another id is not the session's.
        var context = Self.context()
        context.app.sessionState = { _ in SupervisorSessionState(
            session: Self.sessions[1], mcp: [], pendingApprovals: 0, needsLogin: false, models: [], effort: nil) }
        #expect(await propose(["sessionId": w, "control": "interrupt", "reason": "r"], context) == noSession)
        context.app.sessionState = { _ in nil }
        #expect(await propose(["sessionId": w, "control": "interrupt", "reason": "r"], context) == noSession)
    }

    @Test func instructionsAndReasonAreCleanedAndBounded() async throws {
        let long = String(repeating: "keep the plan ", count: 150)
        let action = try await propose(["sessionId": i, "control": "compact", "instructions": .string(long), "reason": "r"]).get()
        guard case .sessionControl(_, .compact(let text?), _) = action else {
            Issue.record("expected compact, got \(action)")
            return
        }
        #expect(text.utf8.count <= 500 && text.hasSuffix("…") && text.hasPrefix("keep the plan"))
        #expect(await propose(["sessionId": i, "control": "compact", "instructions": "a\u{202E}\u{1B}[31mb\u{200B}\n  c  ", "reason": "r\u{200B}"])
            == .success(.sessionControl(sessionId: Self.i, control: .compact(instructions: "ab\n  c"), reason: "r")))
        #expect(await propose(["sessionId": i, "control": "compact", "instructions": " \u{200B}\n", "reason": "r"])
            == .success(.sessionControl(sessionId: Self.i, control: .compact(instructions: nil), reason: "r")))
        let badReason = refused("refused: give a reason of at most 300 bytes")
        #expect(await propose(["sessionId": w, "control": "interrupt", "reason": .string(String(repeating: "a", count: 301))]) == badReason)
        #expect(await propose(["sessionId": w, "control": "interrupt", "reason": "\u{200B}"]) == badReason)
        #expect(await propose(["sessionId": w, "control": "interrupt"]) == badReason)
    }

    @Test func inAProjectThreadTheSessionMustBeTheProjects() async {
        let fields: [String: JSONValue] = ["sessionId": .string(Self.o), "control": "interrupt", "reason": "r"]
        #expect(await propose(fields, Self.context(project: true)) == refused("refused: no session of this project has that id"))
        #expect(await propose(fields, Self.context())
            == .success(.sessionControl(sessionId: Self.o, control: .interrupt, reason: "r")))
        #expect(await propose(["sessionId": w, "control": "interrupt", "reason": "r"], Self.context(project: true))
            == .success(.sessionControl(sessionId: Self.w, control: .interrupt, reason: "r")))
    }

    // MARK: Offering

    @Test func theToolWorksInThePanelAndAProjectThreadWithItsGuidance() throws {
        let tool = try #require(SupervisorTools.registry.tool(named: SessionControlTools.proposeSessionControl))
        #expect(!tool.isReadOnly && tool.worksInPanel && !tool.needsProject && tool.cost == .none)
        #expect(tool.isOffered(in: Self.context()))
        #expect(tool.isOffered(in: Self.context(project: true)))
        #expect(!tool.isOffered(in: ToolContext(kind: .chat)))
        for kind in [SupervisorRunKind.summary, .ideas, .doctor, .briefing] {
            #expect(!tool.isOffered(in: ToolContext(kind: kind, allowsProposals: true, allowsPanelProposals: true)))
        }
        #expect(SessionControlTools.group.guidance
            == "Propose an interrupt, a compact, a model change, stopping a task or a resume only when the user asks for it. "
            + "Look at session_state first.")
    }
}
