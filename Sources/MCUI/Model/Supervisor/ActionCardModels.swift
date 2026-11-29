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
    /// `text` kept every scalar it shows (`SupervisorText.isIntact`); else never saved.
    public let intact: Bool

    /// Nil for another action, another project's note, or one with nothing left to save.
    init?(_ action: ThreadAction, projectPath: String) {
        guard case .saveNote(projectPath, let raw) = action else { return nil }
        let text = ActionCardText.paragraph(raw, maxBytes: SupervisorNoteLimits.maxBytes)
        guard !text.isEmpty else { return nil }
        self.projectPath = projectPath
        self.text = text
        intact = SupervisorText.isIntact(raw, maxLength: SupervisorNoteLimits.maxBytes)
    }
}

/// A control of one session the supervisor proposes, with its reason (its opinion).
public struct SessionControlProposalModel: Equatable, Sendable {
    public let sessionId: String
    public let control: SessionControl
    public let reason: String
    /// Compact's instructions kept every scalar they show; true for other controls.
    public let intact: Bool

    /// Nil for another action, an unusable session id, or a control with an unusable or
    /// empty value (see `ActionCardText.cleaned`).
    init?(_ action: ThreadAction) {
        guard case .sessionControl(let sessionId, let raw, let reason) = action,
              ActionCardText.isCleanId(sessionId),
              let control = ActionCardText.cleaned(raw) else { return nil }
        self.sessionId = sessionId
        self.control = control
        intact = ActionCardText.instructions(of: raw).map { SupervisorText.isIntact($0, maxLength: SupervisorText.Limits.prompt) } ?? true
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

/// The v2 proposals of one message; all nil for a user's message (the caller passes nil)
/// or another action. A message carries one action, so at most one is set.
public struct ActionProposals: Equatable, Sendable {
    public let gitAction: GitActionProposalModel?
    public let note: NoteProposalModel?
    public let sessionControl: SessionControlProposalModel?
    public let decisionReview: DecisionReviewProposalModel?

    init(_ action: ThreadAction?, projectPath: String) {
        gitAction = action.flatMap(GitActionProposalModel.init)
        note = action.flatMap { NoteProposalModel($0, projectPath: projectPath) }
        sessionControl = action.flatMap(SessionControlProposalModel.init)
        decisionReview = action.flatMap(DecisionReviewProposalModel.init)
    }
}

/// How the card models clean the supervisor's values.
enum ActionCardText {
    private static let ellipsis = "…"

    /// Multi-line text sanitized (`SupervisorText.multiline`) and cut to `maxBytes` UTF-8
    /// bytes on a Character boundary, ending in `…` when the cut removed anything.
    static func paragraph(_ raw: String, maxBytes: Int) -> String {
        cut(SupervisorText.multiline(raw, maxLength: maxBytes), maxBytes: maxBytes)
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
        return bytes > 0 && bytes <= maxBytes && TextSanitizer.plain(value, maxLength: bytes + 1).utf8.elementsEqual(value.utf8)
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

    /// Compact's raw instructions, if any.
    static func instructions(of control: SessionControl) -> String? {
        guard case .compact(let instructions?) = control else { return nil }
        return instructions
    }

    /// The control with its instructions sanitized (empty becomes none); nil when an id or a
    /// name is not clean, or a model change changes nothing.
    static func cleaned(_ control: SessionControl) -> SessionControl? {
        switch control {
        case .interrupt, .resume:
            return control
        case .compact(let instructions):
            let text = instructions.map { SupervisorText.multiline($0, maxLength: SupervisorText.Limits.prompt) }
            return .compact(instructions: text?.isEmpty == false ? text : nil)
        case .setModel(let model, let effort):
            guard model != nil || effort != nil,
                  [model, effort].allSatisfy({ $0.map(isCleanId) ?? true }) else { return nil }
            return control
        case .stopTask(let id):
            return isCleanId(id) ? control : nil
        }
    }
}
