import Foundation
import MCProtocol

/// The assistant's proposal cards (spec §6, §8.3, §9): a plan, one brief, a batch of briefs
/// and retiring a note. Each is built from the action its message carries, sanitized once.
/// A value that sanitizing would change is shown cleaned and marks the card not `intact`: such
/// a card can be read, never acted on, because a click acts on the host's record, which holds
/// the uncleaned value.
public enum AssistantCardKind: Equatable, Sendable {
    case plan(GoalPlanCardModel)
    case brief(BriefCardModel)
    case batch([BriefCardModel])
    case retire(RetireNoteCardModel)
    /// A note proposal with a record: saved by id, with its kind, reason and scope.
    case note(NoteProposalModel)

    /// The card for `action`; nil for an action these cards do not draw. `board` gives a plan
    /// its goal's current steps; `notes` the saved notes a retirement names.
    /// `brief` makes (or finds) the card model of a brief at its row: a cache keeps the cleaned
    /// prompt, so a draw does not clean up to 8 KiB again.
    init?(
        _ action: ThreadAction, board: [GoalWithSteps], notes: [KnownNote],
        brief: (Int, SessionBrief) -> BriefCardModel = { BriefCardModel($1) }
    ) {
        switch action {
        case .savePlan(let draft):
            self = .plan(GoalPlanCardModel(draft, current: board.first { $0.id == draft.goalId }))
        case .startBrief(let one):
            self = .brief(brief(0, one))
        case .startBriefs(let briefs):
            guard !briefs.isEmpty, briefs.count <= BoardLimits.batch else { return nil }
            self = .batch(briefs.enumerated().map { brief($0.offset, $0.element) })
        case .retireNote(let id, let reason, let replacement):
            self = .retire(RetireNoteCardModel(noteId: id, reason: reason, replacement: replacement, notes: notes))
        case .saveNote(let path, _, _, _, _):
            guard let note = NoteProposalModel(action, projectPath: path) else { return nil }
            self = .note(note)
        default:
            return nil
        }
    }

    /// Whether `action` is drawn as one of these cards (a note only with its record), told
    /// without building a card model.
    static func isCard(_ action: ThreadAction) -> Bool {
        switch action {
        case .savePlan, .startBrief, .retireNote, .saveNote: true
        case .startBriefs(let briefs): (1...BoardLimits.batch).contains(briefs.count)
        default: false
        }
    }

    /// Whether every value the card would act on is shown as it is.
    var intact: Bool {
        switch self {
        case .plan(let plan): plan.intact
        case .brief(let brief): brief.intact
        case .batch(let briefs): briefs.allSatisfy(\.intact)
        case .retire(let retire): retire.intact
        case .note(let note): note.intact
        }
    }
}

/// A plan the Supervisor drafts for a goal: every step, and for an existing goal what changes.
public struct GoalPlanCardModel: Equatable, Sendable {
    /// How a step of the draft relates to the goal's current plan.
    public enum Change: Equatable, Sendable {
        case added
        case kept
        /// It was at this 1-based position.
        case moved(from: Int)
        /// Its title, note or workflow changed.
        case changed
    }

    public struct Row: Equatable, Sendable, Identifiable {
        /// 1-based position in the draft.
        public let id: Int
        public let title: String
        public let note: String?
        public let workflow: DelegationWorkflow
        /// 1-based positions of the steps it waits for.
        public let dependsOn: [Int]
        /// Nil for a new goal.
        public let change: Change?
    }

    /// Steps drawn before "Show all".
    public static let collapsedRows = 8

    public let goalTitle: String
    public let isNewGoal: Bool
    /// The goal a new version is drafted for; nil for a new goal.
    public let goalId: UUID?
    /// The board holds that goal's current plan, so the changes can be shown. A new version
    /// whose goal the client has not read yet cannot be saved until it has.
    public let knowsCurrent: Bool
    public let rows: [Row]
    /// Titles of the current steps the draft leaves out.
    public let removed: [String]
    public let intact: Bool

    init(_ draft: PlanDraft, current: GoalWithSteps?) {
        goalTitle = SupervisorText.line(draft.goalTitle, maxLength: BoardLimits.titleBytes)
        isNewGoal = draft.goalId == nil
        goalId = draft.goalId
        knowsCurrent = draft.goalId == nil || current != nil
        let steps = current?.steps.sorted { $0.order < $1.order } ?? []
        let positions = Dictionary(steps.enumerated().map { ($1.id, $0 + 1) }) { first, _ in first }
        rows = draft.steps.enumerated().map { index, step in
            Row(
                id: index + 1, title: SupervisorText.line(step.title, maxLength: BoardLimits.titleBytes),
                note: step.note.map { ActionCardText.paragraph($0, maxBytes: BoardLimits.noteBytes) }, workflow: step.workflow,
                dependsOn: step.dependsOn.map { $0 + 1 },
                change: draft.goalId == nil ? nil : Self.change(step, at: index + 1, current: steps, positions: positions))
        }
        let kept = Set(draft.steps.compactMap(\.stepId))
        removed = draft.goalId == nil ? [] : steps.filter { !kept.contains($0.id) }
            .map { SupervisorText.line($0.title, maxLength: BoardLimits.titleBytes) }
        intact = ActionCardText.isClean(draft.goalTitle, maxBytes: BoardLimits.titleBytes)
            && draft.steps.allSatisfy { step in
                ActionCardText.isClean(step.title, maxBytes: BoardLimits.titleBytes)
                    && (step.note.map { ActionCardText.isCleanText($0, maxBytes: BoardLimits.noteBytes) } ?? true)
            }
    }

    private static func change(_ step: DraftStep, at position: Int, current: [GoalStep], positions: [UUID: Int]) -> Change {
        guard let id = step.stepId, let was = positions[id], let old = current.first(where: { $0.id == id }) else { return .added }
        if old.title != step.title || old.note != step.note || old.workflow != step.workflow { return .changed }
        return was == position ? .kept : .moved(from: was)
    }

    /// More steps than a collapsed card draws.
    public var needsExpanding: Bool {
        rows.count > Self.collapsedRows
    }

    /// The rows a card draws: all once opened, else the first `collapsedRows`.
    public func shownRows(opened: Bool) -> [Row] {
        opened || !needsExpanding ? rows : Array(rows.prefix(Self.collapsedRows))
    }

    public var showAllTitle: String {
        "Show all (\(rows.count))"
    }
}

/// One session brief as the host checked it: the facts the start uses, and the whole prompt.
public struct BriefCardModel: Equatable, Sendable {
    /// The brief as the host stored it: what a start sends, exactly.
    public let brief: SessionBrief
    public let title: String
    public let prompt: String
    /// The command the prompt opens with ("/superpowers:writing-plans"), or "plain prompt".
    public let opening: String
    public let intact: Bool

    static let plainPrompt = "plain prompt"

    init(_ brief: SessionBrief) {
        self.brief = brief
        title = SupervisorText.line(brief.title, maxLength: BoardLimits.briefTitleBytes)
        let result = ActionCardText.paragraphResult(brief.prompt, maxBytes: BoardLimits.promptBytes)
        prompt = result.text
        opening = Self.opening(of: brief.prompt)
        intact = ActionCardText.isCleanText(brief.prompt, maxBytes: BoardLimits.promptBytes)
            && ActionCardText.isClean(brief.title, maxBytes: BoardLimits.briefTitleBytes)
            && [brief.model, brief.effort].allSatisfy { $0.map(ActionCardText.isCleanId) ?? true }
    }

    /// The prompt's first word when it is a command, else "plain prompt".
    static func opening(of prompt: String) -> String {
        guard prompt.hasPrefix("/"), let word = prompt.split(whereSeparator: \.isWhitespace).first else { return plainPrompt }
        return SupervisorText.line(String(word), maxLength: ActionCardLimits.idBytes)
    }

    /// The facts line: agent, model, effort, mode and where it works.
    public var facts: [String] {
        Self.facts(of: brief)
    }

    /// The facts of `brief`, made without cleaning its prompt.
    static func facts(of brief: SessionBrief) -> [String] {
        let agent = brief.agent.map { $0 == .codex ? "Codex" : "Claude" } ?? "Project's agent"
        let place = brief.isolation == .worktree ? "own worktree" : "same checkout"
        return [agent, brief.model.map(SupervisorText.idLine) ?? "default model", brief.effort.map(SupervisorText.idLine),
                brief.mode == .plan ? "plan mode" : "rules mode", place].compactMap { $0 }
    }
}

/// Retiring (or replacing) a note the user saved: the old text beside the new one.
public struct RetireNoteCardModel: Equatable, Sendable {
    public let noteId: UUID
    /// The supervisor's reason, labelled as its opinion.
    public let reason: String
    /// The saved note's text, when this client holds it; nil when it does not.
    public let oldText: String?
    public let isGlobal: Bool
    public let replacement: String?
    public let intact: Bool

    init(noteId: UUID, reason: String, replacement: String?, notes: [KnownNote]) {
        self.noteId = noteId
        self.reason = ActionCardText.paragraph(reason, maxBytes: ActionCardLimits.reasonBytes)
        let note = notes.first { $0.id == noteId }
        oldText = note?.text
        isGlobal = note?.isGlobal == true
        self.replacement = replacement.map { ActionCardText.paragraph($0, maxBytes: SupervisorNoteLimits.maxBytes) }
        intact = replacement.map { ActionCardText.isCleanText($0, maxBytes: SupervisorNoteLimits.maxBytes) } ?? true
    }

    public var actionTitle: String {
        replacement == nil ? "Retire note" : "Replace note"
    }
}

/// A saved note this client holds, cleaned for display: the open project's or a global one.
public struct KnownNote: Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let isGlobal: Bool
}

extension SupervisorText {
    /// An id-like value (a model, an effort) on one line.
    static func idLine(_ value: String) -> String {
        line(value, maxLength: ActionCardLimits.idBytes)
    }
}
