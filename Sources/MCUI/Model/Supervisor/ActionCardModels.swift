import Foundation
import MCProtocol

/// The bounds of what the v2 proposal cards show.
public enum ActionCardLimits {
    /// UTF-8 bytes of the supervisor's reason (its opinion, labelled as such).
    public static let reasonBytes = 300
    /// UTF-8 bytes of a session id, a task id, a model or an effort name.
    public static let idBytes = 128
    /// UTF-8 bytes of a project path.
    public static let pathBytes = 4_096
}

/// A git action the supervisor proposes. The card shows only the action and its target;
/// the exact command comes later from the host's own preview.
public struct GitActionProposalModel: Equatable, Sendable {
    public let target: GitTarget
    public let action: GitAction

    /// Nil for another action, or a target that is empty, over its bound or would be
    /// changed by sanitizing.
    init?(_ action: ThreadAction) {
        guard case .gitAction(let target, let gitAction) = action, ActionCardText.isClean(target) else { return nil }
        self.target = target
        self.action = gitAction
    }
}

/// A note the supervisor proposes for this project, sanitized and cut once: what is shown
/// is exactly what a save would send.
public struct NoteProposalModel: Equatable, Sendable {
    public let projectPath: String
    public let text: String
    /// No sanitizer limit changed `text`; else it is never saved.
    public let intact: Bool
    /// The supervisor proposed it for every project (`MemoryScope.global`): this build
    /// shows it but saves project notes only.
    public let isGlobal: Bool

    /// Nil for another action, another project's note, or one with nothing left to save.
    init?(_ action: ThreadAction, projectPath: String) {
        guard case .saveNote(projectPath, let raw, _, _, let scope) = action else { return nil }
        let result = ActionCardText.paragraphResult(raw, maxBytes: SupervisorNoteLimits.maxBytes)
        let text = result.text
        guard !text.isEmpty else { return nil }
        self.projectPath = projectPath
        self.text = text
        intact = !result.capped
        isGlobal = scope == .global
    }
}

/// A control of one session the supervisor proposes, with its reason (its opinion).
public struct SessionControlProposalModel: Equatable, Sendable {
    public let sessionId: String
    public let control: SessionControl
    public let reason: String
    /// Compact's instructions kept every scalar they show; true for other controls.
    public let intact: Bool
    /// The host recorded it as sent (its message's `started`, `recordProposalControl`).
    public let sent: Bool

    /// Nil for another action, an unusable session id, or a control with an unusable or
    /// empty value (see `ActionCardText.cleaned`).
    init?(_ action: ThreadAction, sent: Bool = false) {
        guard case .sessionControl(let sessionId, let raw, let reason) = action,
              ActionCardText.isCleanId(sessionId),
              let (control, intact) = ActionCardText.cleaned(raw) else { return nil }
        self.sessionId = sessionId
        self.control = control
        self.intact = intact
        self.sent = sent
        self.reason = ActionCardText.paragraph(reason, maxBytes: ActionCardLimits.reasonBytes)
    }
}

/// A pending request the supervisor puts in front of the user, with its suggestion and
/// reason (its opinion). The decision stays the user's.
public struct DecisionReviewProposalModel: Equatable, Sendable {
    public let decisionId: UUID
    public let suggestion: Verdict?
    public let reason: String

    /// Nil for another action.
    init?(_ action: ThreadAction) {
        guard case .reviewDecision(let decisionId, let suggestion, let reason) = action else { return nil }
        self.decisionId = decisionId
        self.suggestion = suggestion
        self.reason = ActionCardText.paragraph(reason, maxBytes: ActionCardLimits.reasonBytes)
    }
}

/// A test of one of the user's hooks the doctor proposes (spec §15.3): the command (with
/// anything shaped like a secret redacted) and its config file as the host read them, and the
/// sample the hook gets on stdin. What the card shows is what the proof signs: a command or
/// sample that sanitizing would change is shown cleaned and never run (`intact` false).
public struct HookTestProposalModel: Equatable, Sendable {
    public let agent: AgentKind
    public let event: String
    public let command: String
    public let source: String
    public let sample: String
    /// The hook comes from a project's files, not the user's settings.
    public let projectFile: Bool
    /// Sanitizing changed neither the command nor the sample.
    public let intact: Bool
    /// The host says this test already ran (its message's `started`).
    public let ran: Bool

    /// UTF-8 bytes of a command (the host lists none longer) and of a sample.
    public static let commandBytes = 4 << 10, sampleBytes = 4 << 10

    /// Nil for another action, an unknown agent, or an event or source that is not clean.
    init?(_ action: ThreadAction, ran: Bool) {
        guard case .hookTest(let agent, let event, let command, let source, let sample, let projectFile) = action, agent != .unknown,
              ActionCardText.isCleanId(event), ActionCardText.isClean(source, maxBytes: ActionCardLimits.pathBytes)
        else { return nil }
        self.agent = agent
        self.event = event
        self.source = source
        self.projectFile = projectFile
        self.ran = ran
        intact = ActionCardText.isCleanText(command, maxBytes: Self.commandBytes)
            && ActionCardText.isClean(sample, maxBytes: Self.sampleBytes)
        self.command = intact ? command : ActionCardText.paragraph(command, maxBytes: Self.commandBytes)
        self.sample = intact ? sample : ActionCardText.paragraph(sample, maxBytes: Self.sampleBytes)
    }

    /// What a laptop signs to run it: the same fields the host stored.
    func statement(messageId: UUID) -> PresenceStatement {
        .hookTest(
            messageId: messageId, agent: agent, event: event, source: source, command: command, sample: sample,
            projectFile: projectFile)
    }
}

/// The v2 proposals of one message; all nil for a user's message (the caller passes nil)
/// or another action. A message carries one action, so at most one is set.
public struct ActionProposals: Equatable, Sendable {
    public let gitAction: GitActionProposalModel?
    public let note: NoteProposalModel?
    public let sessionControl: SessionControlProposalModel?
    public let decisionReview: DecisionReviewProposalModel?
    public let hookTest: HookTestProposalModel?
    public let configChange: ConfigChangeProposalModel?
    /// A grant the Supervisor drafted: its card opens the user's grant sheet filled in.
    public let grant: GrantDraft?

    /// `started`: the host recorded that the message's proposal was acted on.
    init(_ action: ThreadAction?, projectPath: String, started: Bool = false) {
        gitAction = action.flatMap(GitActionProposalModel.init)
        note = action.flatMap { NoteProposalModel($0, projectPath: projectPath) }
        sessionControl = action.flatMap { SessionControlProposalModel($0, sent: started) }
        decisionReview = action.flatMap(DecisionReviewProposalModel.init)
        hookTest = action.flatMap { HookTestProposalModel($0, ran: started) }
        configChange = action.flatMap(ConfigChangeProposalModel.init)
        if case .giveGrant(let draft)? = action, draft.projectPath == projectPath { grant = draft } else { grant = nil }
    }
}

/// How the card models clean the supervisor's values.
enum ActionCardText {
    private static let ellipsis = "…"

    /// Multi-line text sanitized (`SupervisorText.multiline`) and cut to `maxBytes` UTF-8
    /// bytes on a Character boundary, ending in `…` when the cut removed anything.
    static func paragraph(_ raw: String, maxBytes: Int) -> String {
        paragraphResult(raw, maxBytes: maxBytes).text
    }

    /// `paragraph`, with whether a sanitizer limit changed it, from the same pass.
    static func paragraphResult(_ raw: String, maxBytes: Int) -> (text: String, capped: Bool) {
        let result = SupervisorText.multilineResult(raw, maxLength: maxBytes)
        return (cut(result.text, maxBytes: maxBytes), result.capped)
    }

    static func cut(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let reserve = ellipsis.utf8.count
        var output = ""
        var bytes = 0
        for character in text {
            let size = character.utf8.count
            guard bytes + size + reserve <= maxBytes else { break }
            output.append(character)
            bytes += size
        }
        return output + ellipsis
    }

    /// A value shown and later sent as it is: within its bound, non-empty, and unchanged by
    /// sanitizing (compared with an uncut sanitize, so a cut is never mistaken for a match).
    static func isClean(_ value: String, maxBytes: Int) -> Bool {
        let bytes = value.utf8.count
        let result = TextSanitizer.plainResult(value, maxLength: bytes + 1)
        return bytes > 0 && bytes <= maxBytes && !result.capped && result.text.utf8.elementsEqual(value.utf8)
    }

    /// Text of one or more lines shown and later signed as it is: within its bound, non-empty,
    /// and unchanged by multi-line sanitizing.
    static func isCleanText(_ value: String, maxBytes: Int) -> Bool {
        let bytes = value.utf8.count
        let result = TextSanitizer.multilineResult(value, maxBytes: bytes + 1)
        return bytes > 0 && bytes <= maxBytes && !result.capped && result.text.utf8.elementsEqual(value.utf8)
    }

        static func isCleanId(_ id: String) -> Bool {
        isClean(id, maxBytes: ActionCardLimits.idBytes)
    }

    static func isClean(_ target: GitTarget) -> Bool {
        switch target {
        case .session(let id): isCleanId(id)
        case .project(let path): isClean(path, maxBytes: ActionCardLimits.pathBytes)
        }
    }

    /// The control with its instructions sanitized (empty becomes none), and whether no
    /// sanitizer limit changed them; nil when an id or a name is not clean, or a model change
    /// changes nothing.
    static func cleaned(_ control: SessionControl) -> (SessionControl, intact: Bool)? {
        switch control {
        case .interrupt, .resume:
            return (control, true)
        case .compact(let instructions):
            let result = instructions.map { SupervisorText.multilineResult($0, maxLength: SupervisorText.Limits.prompt) }
            let text = result.flatMap { $0.text.isEmpty ? nil : $0.text }
            return (.compact(instructions: text), result?.capped != true)
        case .setModel(let model, let effort):
            guard model != nil || effort != nil,
                  [model, effort].allSatisfy({ $0.map(isCleanId) ?? true }) else { return nil }
            return (control, true)
        case .stopTask(let id):
            return isCleanId(id) ? (control, true) : nil
        }
    }
}
