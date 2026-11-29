import Foundation
import MCProtocol

/// The session control proposal (spec §8.4): interrupt a session, compact it, change its model
/// or effort, stop one of its background tasks, or resume it after a restart. The tool only
/// validates, against the session's live state (`SupervisorAppAccess.sessionState`), and
/// returns `ThreadAction.sessionControl`. Nothing is sent to the session: the user's click on
/// the card sends the app's own request, and the client checks the state again then.
///
/// Every value the model gives is matched against the host's lists (the session id against the
/// sessions this run may read, the model against the session's catalog, the task id against
/// its background tasks), so the action carries no free text but the reason and compact's
/// instructions, which are cleaned and bounded. A session open in a terminal is refused.
enum SessionControlTools {
    static let proposeSessionControl = "propose_session_control"
    /// UTF-8 bytes of compact's instructions, after cleaning; longer is cut.
    static let maxInstructionsBytes = 500
    /// UTF-8 bytes of raw instructions looked at; longer is refused before any cleaning.
    static let maxRawBytes = 16 << 10
    /// UTF-8 bytes of an id, a model or an effort the model may give.
    static let maxIdBytes = 128
    /// UTF-8 bytes of an effort name.
    static let maxEffortBytes = 32

    static let controls = ["interrupt", "compact", "set_model", "stop_task", "resume"]

    static let noSession = ToolRefusal("refused: no session of this project has that id")
    static let badControl = ToolRefusal("refused: control is one of interrupt, compact, set_model, stop_task, resume")
    static let inTerminal = ToolRefusal("refused: that session is open in a terminal")
    static let notWorking = ToolRefusal("refused: that session is not working")
    static let notInterrupted = ToolRefusal("refused: that session was not interrupted")
    static let notStructured = ToolRefusal("refused: that session cannot be compacted")
    static let noSuchTask = ToolRefusal("refused: that session has no such background task")
    static let noChange = ToolRefusal("refused: give a model, an effort or both")
    static let unlistedModel = ToolRefusal("refused: that model is not in the session's list (see session_state)")
    static let badEffort = ToolRefusal("refused: an effort is one word such as low, medium or high")
    static let sameModel = ToolRefusal("refused: the session already uses that model and effort")
    static let badInstructions = ToolRefusal("refused: instructions are text of at most 500 bytes")

    static let group = SupervisorToolGroup(
        name: "sessionControl", tools: all,
        guidance: "Propose an interrupt, a compact, a model change, stopping a task or a resume only when the user asks "
            + "for it. Look at \(SessionReadTools.sessionState) first.")

    static let all: [SupervisorTool] = [
        SupervisorTool(
            name: proposeSessionControl,
            description: "Propose one control of a session for the user to click, only when they ask for it: interrupt "
                + "(while it works), compact (optional instructions), set_model (a model from session_state's list "
                + "and/or an effort), stop_task (a background task id from session_state) or resume (after a restart).",
            inputSchema: SupervisorTool.schema(
                ["sessionId": SupervisorTool.string("A session id from list_sessions"),
                 "control": .object(["type": .string("string"), "enum": .array(controls.map(JSONValue.string))]),
                 "reason": SupervisorTool.string("Why, in at most 300 bytes"),
                 "instructions": SupervisorTool.string("compact only: what the summary should keep, at most 500 bytes"),
                 "model": SupervisorTool.string("set_model only: a model id from session_state"),
                 "effort": SupervisorTool.string("set_model only: an effort such as low, medium or high"),
                 "taskId": SupervisorTool.string("stop_task only: a background task id from session_state")],
                required: ["sessionId", "control", "reason"]),
            kinds: [.chat], needsProject: false, worksInPanel: true, handler: .propose(propose(_:_:)))
    ]

    /// The control, when the session is one this run may read, is not in a terminal, and its
    /// live state allows it.
    @Sendable static func propose(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard let id = sessionId(input["sessionId"], in: context), let state = await context.app.sessionState(id),
              state.session.id == id else { return .failure(noSession) }
        guard case .string(let name)? = input["control"], controls.contains(name) else { return .failure(badControl) }
        guard let reason = DecisionReviewTools.reason(input["reason"]) else { return .failure(DecisionReviewTools.badReason) }
        guard state.session.drive != .terminal else { return .failure(inTerminal) }
        return control(name, input, state).map { .sessionControl(sessionId: id, control: $0, reason: reason) }
    }

    /// The control `name` (one of `controls`) asks for, checked against the session's state.
    static func control(_ name: String, _ input: JSONValue, _ state: SupervisorSessionState) -> Result<SessionControl, ToolRefusal> {
        let session = state.session
        switch name {
        case "interrupt":
            return [.working, .waitingOnMe].contains(session.status) ? .success(.interrupt) : .failure(notWorking)
        case "resume":
            return session.status == .interrupted ? .success(.resume) : .failure(notInterrupted)
        case "compact":
            guard session.drive == .structured else { return .failure(notStructured) }
            return instructions(input["instructions"]).map { .compact(instructions: $0) }
        case "stop_task":
            guard case .string(let task)? = input["taskId"],
                  session.backgroundTasks?.prefix(BackgroundTaskInfo.maxTasks).contains(where: { $0.id == task }) == true
            else { return .failure(noSuchTask) }
            return .success(.stopTask(id: task))
        default:
            return modelChange(input, state)
        }
    }

    /// A model from the session's list and/or a plain effort name, which together differ from
    /// what the session uses now.
    static func modelChange(_ input: JSONValue, _ state: SupervisorSessionState) -> Result<SessionControl, ToolRefusal> {
        guard let model = optionalString(input["model"]), let effort = optionalString(input["effort"]),
              model != nil || effort != nil else { return .failure(noChange) }
        if let model, !state.models.prefix(SessionReadTools.maxListed).contains(model) { return .failure(unlistedModel) }
        if let effort, !isEffortName(effort) { return .failure(badEffort) }
        let current = [state.session.model, state.effort]
        guard [model ?? current[0], effort ?? current[1]] != current else { return .failure(sameModel) }
        return .success(.setModel(model: model, effort: effort))
    }

    /// The id of a session this run may read: exactly one of `readableSessions`.
    static func sessionId(_ value: JSONValue?, in context: ToolContext) -> String? {
        guard case .string(let raw)? = value, (1...maxIdBytes).contains(raw.utf8.count) else { return nil }
        return context.readableSessions.contains { $0.id == raw } ? raw : nil
    }

    /// `.some(nil)` for an absent or null field, `.some(value)` for a non-empty string within
    /// `maxIdBytes`, nil (refused) for anything else.
    static func optionalString(_ value: JSONValue?) -> String?? {
        switch value {
        case nil, .null?: .some(nil)
        case .string(let raw)? where (1...maxIdBytes).contains(raw.utf8.count): .some(raw)
        default: nil
        }
    }

    /// 1–32 ASCII letters, digits, `-` or `_`: the shape of every effort the agents list.
    static func isEffortName(_ text: String) -> Bool {
        (1...maxEffortBytes).contains(text.utf8.count) && text.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
        }
    }

    /// A terminal control sequence (CSI: ESC or U+009B, then parameters and one final byte).
    private static let controlSequence = try! NSRegularExpression(pattern: "(?:\u{1B}\\[|\u{9B})[0-?]*[ -/]*[@-~]")

    /// Compact's instructions: none when absent, null or empty once cleaned; else with whole
    /// terminal sequences removed, cleaned (`SupervisorText.clean`), trimmed and cut to
    /// `maxInstructionsBytes`. Refused when not a string or longer than `maxRawBytes`.
    static func instructions(_ value: JSONValue?) -> Result<String?, ToolRefusal> {
        switch value {
        case nil, .null?:
            return .success(nil)
        case .string(let raw)? where raw.utf8.count <= maxRawBytes:
            let plain = controlSequence.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
            let cleaned = SupervisorText.clean(plain, maxBytes: maxRawBytes).trimmingCharacters(in: .whitespacesAndNewlines)
            let text = SupervisorText.bounded(cleaned, maxBytes: maxInstructionsBytes)
            return .success(text.isEmpty ? nil : text)
        default:
            return .failure(badInstructions)
        }
    }
}
