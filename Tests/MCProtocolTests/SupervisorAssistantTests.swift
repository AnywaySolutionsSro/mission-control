import Foundation
import Testing
@testable import MCProtocol

/// A1: the assistant's contracts on the wire. Every new action is only a proposal; what an
/// older peer cannot read is inert, and what would widen a session or a grant never decodes.
@Suite struct SupervisorAssistantTests {
    static func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
    }

    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func brief(_ title: String = "Add CSV export", mode: PermissionMode = .plan) -> SessionBrief {
        SessionBrief(
            title: title, prompt: "Plan the export, then stop.", workflow: .plan, agent: .claude, model: "sonnet",
            effort: "medium", mode: mode, isolation: .worktree, stepId: id(7))!
    }

    static let draft = PlanDraft(
        goalId: id(1), goalTitle: "Ship CSV export", projectPath: "/tmp/demo",
        steps: [
            DraftStep(title: "Plan the export", note: "Columns first.", workflow: .plan),
            DraftStep(stepId: id(3), title: "Build it", workflow: .implement, dependsOn: [0]),
        ],
        baseRevision: 4)

    static let grant = GrantDraft(
        scope: .startSessions(max: 3, modes: [.plan], worktreeOnly: true), projectPath: "/tmp/demo", goalId: id(1),
        durationSeconds: 7_200)!

    static let samples: [ThreadAction] = [
        .savePlan(draft),
        .savePlan(PlanDraft(goalId: nil, goalTitle: "No project", projectPath: nil, steps: [], baseRevision: nil)),
        .startBrief(brief()),
        .startBrief(SessionBrief(
            title: "Look around", prompt: "Read the parser.", workflow: .research, agent: nil, model: nil, effort: nil,
            mode: .rules, isolation: .sameCheckout, stepId: nil)!),
        .startBriefs([brief("One"), brief("Two", mode: .rules)]),
        .retireNote(noteId: id(9), reason: "We moved to Fridays.", replacement: "We release on Fridays."),
        .retireNote(noteId: id(9), reason: "No longer true.", replacement: nil),
        .giveGrant(grant),
        .giveGrant(GrantDraft(scope: .messageOwnSessions(maxPerHour: 12), projectPath: "/tmp/demo", durationSeconds: 60)!),
        .giveGrant(GrantDraft(scope: .controlOwnSessions, projectPath: "/tmp/demo", durationSeconds: 28_800)!),
        .saveNote(projectPath: "/tmp/demo", text: "We chose SQLite.", kind: .decision, reason: "No server to run.", scope: .global),
        .saveNote(projectPath: "/tmp/demo", text: "Tabs, not spaces.", kind: .preference),
    ]

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        try JSONEncoder().encode(value)
    }

    static func decode<Value: Decodable>(_ type: Value.Type = Value.self, _ data: Data) throws -> Value {
        try JSONDecoder().decode(type, from: data)
    }

    static func decode<Value: Decodable>(_ type: Value.Type = Value.self, _ json: String) throws -> Value {
        try decode(type, Data(json.utf8))
    }

    /// A brief as the wire carries it, with one field replaced.
    static func briefJSON(mode: String = "plan", isolation: String = "worktree") -> String {
        """
        {"title":"t","prompt":"p","workflow":"plan","mode":"\(mode)","isolation":"\(isolation)"}
        """
    }

    static func decodeBrief(mode: String) throws -> SessionBrief {
        try decode(SessionBrief.self, briefJSON(mode: mode))
    }

    // MARK: - Actions

    @Test func everyNewActionRoundTrips() throws {
        for action in Self.samples {
            #expect(try Self.decode(ThreadAction.self, Self.encode(action)) == action)
        }
    }

    @Test func aNewActionIsOneNamedCase() throws {
        let names = try Self.samples.map { action in
            try #require(try Self.decode([String: JSONValue].self, Self.encode(action)).keys.first)
        }
        #expect(Set(names) == ["savePlan", "startBrief", "startBriefs", "retireNote", "giveGrant", "saveNote"])
    }

    @Test func anOlderClientReadsANewActionAsUnknown() throws {
        #expect(try JSONDecoder().decode(ThreadAction.self, from: Data(#"{"fromTheFuture":{}}"#.utf8)) == .unknown)
    }

    @Test func aMessageWithAMalformedNewActionStillArrivesWithoutIt() throws {
        let message = ThreadMessage(
            id: Self.id(1), projectPath: "/tmp/demo", role: .supervisor, body: "A plan.", at: Self.at, ideaId: nil,
            action: .startBrief(Self.brief()))
        let json = String(decoding: try Self.encode(message), as: UTF8.self)
        #expect(json.contains(#""mode":"plan""#))
        let widened = json.replacingOccurrences(of: #""mode":"plan""#, with: #""mode":"bypass""#)
        let read = try Self.decode(ThreadMessage.self, widened)
        #expect(read.action == nil)
        #expect(read.body == "A plan.")
    }

    @Test func aBatchIsOneToFourBriefs() throws {
        let one = try Self.encode(ThreadAction.startBriefs([Self.brief()]))
        #expect(try Self.decode(ThreadAction.self, one) == .startBriefs([Self.brief()]))
        let five = String(decoding: try Self.encode(ThreadAction.startBriefs(Array(repeating: Self.brief(), count: 5))), as: UTF8.self)
        #expect(throws: DecodingError.self) { try Self.decode(ThreadAction.self, five) }
        #expect(throws: DecodingError.self) { try Self.decode(ThreadAction.self, #"{"startBriefs":{"briefs":[]}}"#) }
    }

    @Test func aNoteWithoutItsNewFieldsIsSentAndReadAsBefore() throws {
        let plain = ThreadAction.saveNote(projectPath: "/p", text: "Fridays")
        let fields = try #require(try Self.decode([String: [String: JSONValue]].self, Self.encode(plain))["saveNote"])
        #expect(Set(fields.keys) == ["projectPath", "text"])
        #expect(try Self.decode(ThreadAction.self, #"{"saveNote":{"projectPath":"/p","text":"Fridays"}}"#) == plain)
        guard case .saveNote(_, _, let kind, let reason, let scope) = plain else { return }
        #expect(kind == nil && reason == nil && scope == nil)
        // A kind or a scope from a newer host is read as the plainest one; the note still arrives.
        let newer = #"{"saveNote":{"projectPath":"/p","text":"Fridays","kind":"rumour","scope":"galaxy"}}"#
        #expect(try Self.decode(ThreadAction.self, newer) == .saveNote(projectPath: "/p", text: "Fridays", kind: .fact, scope: .project))
        let long = String(repeating: "r", count: BoardLimits.noteBytes + 1)
        #expect(throws: DecodingError.self) {
            try Self.decode(ThreadAction.self, #"{"saveNote":{"projectPath":"/p","text":"t","reason":"\#(long)"}}"#)
        }
    }

    @Test func aStoredNoteCarriesItsKindReasonAndScopeWhenItHasThem() throws {
        let old = #"{"id":"00000000-0000-0000-0000-000000000001","projectPath":"/p","text":"Fridays","createdAt":0}"#
        let read = try Self.decode(SupervisorNote.self, old)
        #expect(read.kind == nil && read.reason == nil && read.scope == nil && read.text == "Fridays")
        #expect(read == SupervisorNote(id: Self.id(1), projectPath: "/p", text: "Fridays", createdAt: Date(timeIntervalSinceReferenceDate: 0)))
        let full = SupervisorNote(
            id: Self.id(2), projectPath: "/p", text: "SQLite", createdAt: Self.at, kind: .decision, reason: "No server.", scope: .global)
        #expect(try Self.decode(SupervisorNote.self, Self.encode(full)) == full)
        #expect(MemoryScope.allCases.map(\.rawValue) == ["project", "global"])
    }

    @Test func aRetirementStaysInsideANotesBounds() throws {
        func json(reason: String, replacement: String) -> String {
            #"{"retireNote":{"noteId":"00000000-0000-0000-0000-000000000009","reason":"\#(reason)","replacement":"\#(replacement)"}}"#
        }
        #expect(try Self.decode(ThreadAction.self, json(reason: "", replacement: "new"))
            == .retireNote(noteId: Self.id(9), reason: "", replacement: "new"))
        let long = String(repeating: "x", count: 501)
        #expect(throws: DecodingError.self) { try Self.decode(ThreadAction.self, json(reason: long, replacement: "new")) }
        #expect(throws: DecodingError.self) { try Self.decode(ThreadAction.self, json(reason: "r", replacement: long)) }
        #expect(throws: DecodingError.self) { try Self.decode(ThreadAction.self, json(reason: "r", replacement: "")) }
    }

    // MARK: - Briefs

    @Test func aBriefNeverDecodesAnUnsafeMode() throws {
        #expect(throws: DecodingError.self) { try Self.decodeBrief(mode: "bypass") }
        #expect(throws: DecodingError.self) { try Self.decodeBrief(mode: "acceptEdits") }
        #expect(throws: DecodingError.self) { try Self.decodeBrief(mode: "fromTheFuture") }
        #expect(throws: DecodingError.self) { try Self.decodeBrief(mode: "") }
        #expect(try Self.decodeBrief(mode: "plan").mode == .plan)
        #expect(try Self.decodeBrief(mode: "rules").mode == .rules)
    }

    @Test func aBriefIsNeverBuiltWithAnUnsafeMode() {
        for mode in PermissionMode.allCases {
            let brief = SessionBrief(
                title: "t", prompt: "p", workflow: .free, agent: nil, model: nil, effort: nil, mode: mode,
                isolation: .worktree, stepId: nil)
            #expect((brief != nil) == (mode == .plan || mode == .rules))
        }
        #expect(SessionBrief.allowedModes == [.plan, .rules])
    }

    @Test func aBriefStaysInsideItsBounds() throws {
        func brief(title: String = "t", prompt: String = "p", agent: AgentKind? = nil, model: String? = nil, effort: String? = nil) -> SessionBrief? {
            SessionBrief(
                title: title, prompt: prompt, workflow: .free, agent: agent, model: model, effort: effort, mode: .plan,
                isolation: .worktree, stepId: nil)
        }
        #expect(brief(title: String(repeating: "t", count: 80), prompt: String(repeating: "p", count: 8_192)) != nil)
        #expect(brief(title: String(repeating: "t", count: 81)) == nil)
        #expect(brief(title: "") == nil)
        #expect(brief(prompt: String(repeating: "p", count: 8_193)) == nil)
        #expect(brief(prompt: "") == nil)
        #expect(brief(title: String(repeating: "é", count: 41)) == nil)
        #expect(brief(agent: .claude) != nil && brief(agent: .codex) != nil)
        #expect(brief(agent: .unknown) == nil)
        #expect(brief(model: String(repeating: "m", count: 128), effort: "high") != nil)
        #expect(brief(model: String(repeating: "m", count: 129)) == nil)
        #expect(brief(model: "") == nil)
        #expect(brief(effort: String(repeating: "e", count: 129)) == nil)
        #expect(brief(effort: "") == nil)
        // The same on the wire: a 9 KiB prompt or an agent this version does not know is no brief.
        let long = String(repeating: "p", count: 9 << 10)
        #expect(throws: DecodingError.self) {
            try Self.decode(SessionBrief.self, #"{"title":"t","prompt":"\#(long)","workflow":"plan","mode":"plan","isolation":"worktree"}"#)
        }
        #expect(throws: DecodingError.self) {
            try Self.decode(SessionBrief.self, #"{"title":"t","prompt":"p","workflow":"plan","agent":"gemini","mode":"plan","isolation":"worktree"}"#)
        }
        let codex = #"{"title":"t","prompt":"p","workflow":"plan","agent":"codex","mode":"plan","isolation":"worktree"}"#
        #expect(try Self.decode(SessionBrief.self, codex).agent == .codex)
    }

    @Test func aBriefNeverGuessesItsIsolation() throws {
        #expect(throws: DecodingError.self) { try Self.decode(SessionBrief.self, Self.briefJSON(isolation: "elsewhere")) }
        #expect(try Self.decode(SessionBrief.self, Self.briefJSON(isolation: "sameCheckout")).isolation == .sameCheckout)
        let read = try Self.decode(SessionBrief.self, Self.briefJSON())
        #expect(read.isolation == .worktree)
        #expect(read.agent == nil && read.model == nil && read.effort == nil && read.stepId == nil)
    }

    @Test func implementAndDebugWorkInAWorktreeByDefault() {
        for workflow in DelegationWorkflow.allCases {
            #expect(workflow.defaultIsolation == ([.implement, .debug].contains(workflow) ? .worktree : .sameCheckout))
        }
    }

    // MARK: - Plans

    @Test func aPlanDraftHoldsAtMostFortySteps() throws {
        let step = DraftStep(title: "s", workflow: .free)
        func json(_ count: Int) throws -> Data {
            try Self.encode(PlanDraft(
                goalId: nil, goalTitle: "g", projectPath: nil, steps: Array(repeating: step, count: count), baseRevision: nil))
        }
        #expect(try Self.decode(PlanDraft.self, json(BoardLimits.steps)).steps.count == 40)
        #expect(throws: DecodingError.self) { try Self.decode(PlanDraft.self, try json(BoardLimits.steps + 1)) }
    }

    @Test func aDraftStepWithoutOptionalFieldsDecodes() throws {
        let step = try Self.decode(DraftStep.self, #"{"title":"Plan","workflow":"plan"}"#)
        #expect(step == DraftStep(title: "Plan", workflow: .plan))
        #expect(step.stepId == nil && step.note == nil && step.dependsOn.isEmpty)
        #expect(throws: DecodingError.self) { try Self.decode(DraftStep.self, #"{"title":"Plan","workflow":"improvise"}"#) }
        let many = "[" + Array(repeating: "0", count: BoardLimits.steps + 1).joined(separator: ",") + "]"
        #expect(throws: DecodingError.self) {
            try Self.decode(DraftStep.self, #"{"title":"Plan","workflow":"plan","dependsOn":\#(many)}"#)
        }
    }

    @Test func theBoardTypesRoundTrip() throws {
        let goal = Goal(id: Self.id(1), title: "Ship CSV export", projectPath: "/tmp/demo", status: .active, follows: true, createdAt: Self.at)
        #expect(try Self.decode(Goal.self, Self.encode(goal)) == goal)
        let step = GoalStep(
            id: Self.id(2), goalId: goal.id, order: 1, title: "Build it", note: nil, workflow: .implement,
            dependsOn: [Self.id(3)], manual: .todo, sessionId: "s1", derived: .needsYou)
        #expect(try Self.decode(GoalStep.self, Self.encode(step)) == step)
        #expect(Goal.Status.allCases.map(\.rawValue) == ["active", "paused", "done", "dropped"])
        #expect(GoalStep.ManualStatus.allCases.map(\.rawValue) == ["todo", "done", "skipped"])
        #expect(DerivedStatus.allCases.map(\.rawValue) == ["proposed", "running", "needsYou", "finished", "failed"])
        #expect(DelegationWorkflow.allCases.map(\.rawValue) == ["brainstorm", "plan", "implement", "review", "debug", "research", "free"])
        #expect(MemoryKind.allCases.map(\.rawValue) == ["fact", "preference", "decision"])
        #expect(throws: DecodingError.self) { try Self.decode(DerivedStatus.self, #""approved""#) }
        #expect(ManualStatus.allCases == GoalStep.ManualStatus.allCases)
        let board = GoalWithSteps(goal: goal, steps: [step])
        #expect(try Self.decode(GoalWithSteps.self, Self.encode(board)) == board)
        #expect(board.id == goal.id)
    }

    @Test func aGoalCarriesThePlanRevisionADraftIsBasedOn() throws {
        let goal = Goal(id: Self.id(1), title: "Ship", projectPath: nil, status: .active, follows: false, createdAt: Self.at, revision: 4)
        #expect(try Self.decode(Goal.self, Self.encode(goal)).revision == 4)
        #expect(Goal(id: Self.id(1), title: "Ship", projectPath: nil, status: .active, follows: false, createdAt: Self.at).revision == 0)
        let json = String(decoding: try Self.encode(goal), as: UTF8.self)
        #expect(json.contains(#""revision":4"#))
        // A peer that does not send it reads as never saved; a negative one is no goal.
        #expect(try Self.decode(Goal.self, json.replacingOccurrences(of: #""revision":4"#, with: #""x":4"#)).revision == 0)
        #expect(throws: DecodingError.self) { try Self.decode(Goal.self, json.replacingOccurrences(of: #""revision":4"#, with: #""revision":-1"#)) }
        #expect(Self.draft.baseRevision == goal.revision)
    }

    @Test func whatIsOnlyShownIsReadLeniently() throws {
        let goal = Goal(id: Self.id(1), title: "Ship", projectPath: "/tmp/demo", status: .active, follows: true, createdAt: Self.at)
        let goalJSON = String(decoding: try Self.encode(goal), as: UTF8.self)
        #expect(try Self.decode(Goal.self, goalJSON.replacingOccurrences(of: #""active""#, with: #""archived""#)).status == .paused)
        let step = GoalStep(
            id: Self.id(2), goalId: goal.id, order: 0, title: "Build", note: "n", workflow: .implement, dependsOn: [],
            manual: .done, sessionId: "s1", derived: .running)
        let stepJSON = String(decoding: try Self.encode(step), as: UTF8.self)
        #expect(try Self.decode(GoalStep.self, stepJSON.replacingOccurrences(of: #""done""#, with: #""blocked""#)).manual == .todo)
        #expect(try Self.decode(GoalStep.self, stepJSON.replacingOccurrences(of: #""running""#, with: #""paused""#)).derived == nil)
        #expect(try Self.decode(MemoryKind.self, #""rumour""#) == .fact)
        #expect(try Self.decode(SupervisorProposal.State.self, #""archived""#) == .stale)
        // What shapes a session stays strict.
        #expect(throws: DecodingError.self) {
            try Self.decode(GoalStep.self, stepJSON.replacingOccurrences(of: #""implement""#, with: #""improvise""#))
        }
    }

    @Test func theBoardTypesStayInsideTheirBounds() throws {
        func goal(_ title: String, path: String? = nil, revision: Int = 0) -> Goal {
            Goal(id: Self.id(1), title: title, projectPath: path, status: .active, follows: false, createdAt: Self.at, revision: revision)
        }
        func step(_ title: String = "t", note: String? = nil, session: String? = nil, order: Int = 0, dependsOn: [UUID] = [], goal: Int = 1) -> GoalStep {
            GoalStep(
                id: Self.id(2), goalId: Self.id(goal), order: order, title: title, note: note, workflow: .free, dependsOn: dependsOn,
                manual: .todo, sessionId: session, derived: nil)
        }
        func refused<Value: Codable>(_ value: Value) -> Bool {
            (try? Self.decode(Value.self, Self.encode(value))) == nil
        }
        let long = String(repeating: "x", count: 121)
        #expect(goal(String(repeating: "x", count: 120), path: "/p").isWithinLimits && !refused(goal("ok", path: "/p")))
        for bad in [goal(long), goal(""), goal("ok", path: ""), goal("ok", path: String(repeating: "p", count: 4_097)), goal("ok", revision: -1)] {
            #expect(!bad.isWithinLimits && refused(bad))
        }
        #expect(step(note: String(repeating: "n", count: 500), session: "s1", dependsOn: [Self.id(3)]).isWithinLimits && !refused(step()))
        for bad in [
            step(long), step(""), step(note: String(repeating: "n", count: 501)), step(note: ""),
            step(session: String(repeating: "s", count: 129)), step(session: ""), step(order: -1),
            step(dependsOn: [Self.id(2)]), step(dependsOn: (100..<141).map(Self.id)),
        ] {
            #expect(!bad.isWithinLimits && refused(bad))
        }
        let full = GoalWithSteps(goal: goal("ok"), steps: Array(repeating: step(), count: 40))
        #expect(full.isWithinLimits && !refused(full))
        for bad in [
            GoalWithSteps(goal: goal("ok"), steps: Array(repeating: step(), count: 41)),
            GoalWithSteps(goal: goal("ok"), steps: [step(goal: 9)]),
        ] {
            #expect(!bad.isWithinLimits && refused(bad))
        }
    }

    @Test func aPlanDraftDependsOnlyOnItsOwnOtherSteps() throws {
        func draft(_ steps: [DraftStep], title: String = "g", path: String? = nil, base: Int? = nil) -> PlanDraft {
            PlanDraft(goalId: nil, goalTitle: title, projectPath: path, steps: steps, baseRevision: base)
        }
        func step(_ dependsOn: [Int] = [], title: String = "s", note: String? = nil) -> DraftStep {
            DraftStep(title: title, note: note, workflow: .free, dependsOn: dependsOn)
        }
        func refused(_ draft: PlanDraft) -> Bool {
            (try? Self.decode(PlanDraft.self, Self.encode(draft))) == nil
        }
        #expect(draft([step(), step([0]), step([0, 1])], path: "/p", base: 0).isWithinLimits)
        #expect(draft([step([1]), step()]).isWithinLimits)
        for bad in [
            draft([step([0])]), draft([step(), step([2])]), draft([step(), step([-1])]), draft([step(), step([0, 0])]),
            draft([step([.max])]), draft([step()], title: ""), draft([step()], title: String(repeating: "g", count: 121)),
            draft([step()], path: ""), draft([step()], base: -1), draft([step(title: "")]),
            draft([step(title: String(repeating: "s", count: 121))]), draft([step(note: String(repeating: "n", count: 501))]),
        ] {
            #expect(!bad.isWithinLimits && refused(bad))
        }
        // A plan too long to save is no action at all.
        let action = String(decoding: try Self.encode(ThreadAction.savePlan(draft([step(), step([2])]))), as: UTF8.self)
        #expect(throws: DecodingError.self) { try Self.decode(ThreadAction.self, action) }
    }

    @Test func theLimitsAreTheSpecs() {
        #expect(BoardLimits.goals == 30)
        #expect(BoardLimits.steps == 40)
        #expect(BoardLimits.titleBytes == 120)
        #expect(BoardLimits.noteBytes == 500)
        #expect(BoardLimits.promptBytes == 8_192)
        #expect(BoardLimits.batch == 4)
        #expect(BoardLimits.briefTitleBytes == 80)
    }

    // MARK: - Proposals and origins

    @Test func aProposalRecordRoundTripsAndChangesStateByCopy() throws {
        let open = SupervisorProposal(id: Self.id(1), messageId: Self.id(2), action: .startBrief(Self.brief()), state: .open, doneBy: nil)
        #expect(try Self.decode(SupervisorProposal.self, Self.encode(open)) == open)
        let done = open.with(state: .done, doneBy: .grant(Self.id(5)))
        #expect(done.state == .done && done.doneBy == .grant(Self.id(5)))
        #expect(done.id == open.id && done.messageId == open.messageId && done.action == open.action)
        #expect(open.state == .open && open.doneBy == nil)
        #expect(try Self.decode(SupervisorProposal.self, Self.encode(done)) == done)
        let byUser = open.with(state: .done, doneBy: .user)
        #expect(try Self.decode(SupervisorProposal.self, Self.encode(byUser)).doneBy == .user)
        #expect(SupervisorProposal.State.allCases.map(\.rawValue) == ["open", "done", "dismissed", "stale"])
        #expect(open.with(state: .dismissed) == open.with(state: .dismissed, doneBy: nil))
        #expect(SupervisorProposal(id: Self.id(1), messageId: Self.id(2), action: .startBrief(Self.brief()), state: .open) == open)
    }

    @Test func whoCarriedAProposalOutHasOneWireForm() throws {
        typealias Actor = SupervisorProposal.Actor
        #expect(String(decoding: try Self.encode(Actor.user), as: UTF8.self) == #"{"user":{}}"#)
        #expect(String(decoding: try Self.encode(Actor.grant(Self.id(5))), as: UTF8.self)
            == #"{"grant":{"id":"00000000-0000-0000-0000-000000000005"}}"#)
        for actor in [Actor.user, .grant(Self.id(5))] {
            #expect(try Self.decode(Actor.self, Self.encode(actor)) == actor)
        }
        for hostile in [
            "{}", #"{"grant":{}}"#, #"{"grant":{"id":"not-a-uuid"}}"#, #"{"grant":{"_0":"00000000-0000-0000-0000-000000000005"}}"#,
            #"{"model":{}}"#, #"{"user":{},"grant":{"id":"00000000-0000-0000-0000-000000000005"}}"#, #""user""#,
        ] {
            #expect(throws: DecodingError.self) { try Self.decode(Actor.self, hostile) }
        }
    }

    @Test func aProposalThisVersionCannotReadIsStale() throws {
        let unknown = SupervisorProposal(id: Self.id(1), messageId: Self.id(2), action: .unknown, state: .open, doneBy: nil)
        #expect(unknown.state == .stale)
        #expect(unknown.with(state: .open).state == .stale && unknown.with(state: .done, doneBy: .user).state == .stale)
        let head = #"{"id":"00000000-0000-0000-0000-000000000001","messageId":"00000000-0000-0000-0000-000000000002","state":"open""#
        // An action from a newer host, one that asks for more than it may, and none at all.
        for action in [#","action":{"fromTheFuture":{}}"#, #","action":{"startBrief":{"brief":{"mode":"bypass"}}}"#, ""] {
            let read = try Self.decode(SupervisorProposal.self, head + action + "}")
            #expect(read.action == .unknown && read.state == .stale && read.doneBy == nil)
        }
        let known = try Self.decode(SupervisorProposal.self, head + #","action":{"saveNote":{"projectPath":"/p","text":"t"}}}"#)
        #expect(known.state == .open && known.action == .saveNote(projectPath: "/p", text: "t"))
    }

    @Test func aStartOriginWithoutAProposalIdStillDecodes() throws {
        #expect(try JSONDecoder().decode(StartOrigin.self, from: Data(#"{"messageId":null,"ideaId":null}"#.utf8)).proposalId == nil)
    }

    @Test func aStartOriginCarriesItsProposal() throws {
        let origin = StartOrigin(proposal: Self.id(4))
        #expect(origin.proposalId == Self.id(4) && origin.messageId == nil && origin.ideaId == nil)
        #expect(try Self.decode(StartOrigin.self, Self.encode(origin)) == origin)
        // An origin without one is sent as before: an older host reads the same two fields.
        let plain = try Self.decode([String: JSONValue].self, Self.encode(StartOrigin(messageId: Self.id(1), ideaId: nil)))
        #expect(plain["proposalId"] == nil)
        #expect(StartOrigin(messageId: Self.id(1), ideaId: Self.id(2)).proposalId == nil)
    }

    // MARK: - Grants

    @Test func aGrantDraftStaysInsideItsLimits() {
        func draft(_ scope: SupervisorGrant.Scope, seconds: Int = 3_600, path: String = "/tmp/demo") -> GrantDraft? {
            GrantDraft(scope: scope, projectPath: path, durationSeconds: seconds)
        }
        #expect(draft(.startSessions(max: 1, modes: [.plan, .rules], worktreeOnly: false)) != nil)
        #expect(draft(.startSessions(max: 6, modes: [.rules], worktreeOnly: true)) != nil)
        #expect(draft(.startSessions(max: 0, modes: [.plan], worktreeOnly: true)) == nil)
        #expect(draft(.startSessions(max: 7, modes: [.plan], worktreeOnly: true)) == nil)
        #expect(draft(.startSessions(max: .max, modes: [.plan], worktreeOnly: true)) == nil)
        #expect(draft(.startSessions(max: 2, modes: [], worktreeOnly: true)) == nil)
        #expect(draft(.startSessions(max: 2, modes: [.plan, .acceptEdits], worktreeOnly: true)) == nil)
        #expect(draft(.startSessions(max: 2, modes: [.bypass], worktreeOnly: true)) == nil)
        #expect(draft(.messageOwnSessions(maxPerHour: 1)) != nil)
        #expect(draft(.messageOwnSessions(maxPerHour: 0)) == nil)
        #expect(draft(.messageOwnSessions(maxPerHour: 13)) == nil)
        #expect(draft(.messageOwnSessions(maxPerHour: .min)) == nil)
        #expect(draft(.controlOwnSessions) != nil)
        #expect(draft(.controlOwnSessions, seconds: 0) == nil)
        #expect(draft(.controlOwnSessions, seconds: -1) == nil)
        #expect(draft(.controlOwnSessions, seconds: 28_801) == nil)
        #expect(draft(.controlOwnSessions, seconds: .max) == nil)
        #expect(draft(.controlOwnSessions, path: "") == nil)
        #expect(draft(.controlOwnSessions, path: String(repeating: "p", count: 4_097)) == nil)
        #expect(SupervisorGrant.Limits.defaultDurationSeconds == 7_200)
    }

    @Test func aGrantDraftThatAsksForMoreNeverDecodes() throws {
        let json = String(decoding: try Self.encode(Self.grant), as: UTF8.self)
        #expect(try Self.decode(GrantDraft.self, json) == Self.grant)
        for (from, to) in [(#""max":3"#, #""max":60"#), (#"["plan"]"#, #"["bypass"]"#), ("7200", "999999"), (#"\/tmp\/demo"#, "")] {
            #expect(json.contains(from))
            #expect(throws: DecodingError.self) { try Self.decode(GrantDraft.self, json.replacingOccurrences(of: from, with: to)) }
        }
        // A mode this version does not know is refused, not read as the mode that asks the most.
        #expect(throws: DecodingError.self) {
            try Self.decode(GrantDraft.self, json.replacingOccurrences(of: #"["plan"]"#, with: #"["fromTheFuture"]"#))
        }
    }

    @Test func aGrantRoundTripsAndIsRefusedOutsideItsLimits() throws {
        func grant(_ scope: SupervisorGrant.Scope = .controlOwnSessions, expires: TimeInterval = 7_200, uses: Int = 0) -> SupervisorGrant? {
            SupervisorGrant(
                id: Self.id(1), scope: scope, projectPath: "/tmp/demo", goalId: nil, createdAt: Self.at,
                expiresAt: Self.at.addingTimeInterval(expires), uses: uses, revokedAt: nil)
        }
        let given = try #require(grant(.startSessions(max: 2, modes: [.plan], worktreeOnly: true), uses: 1))
        #expect(try Self.decode(SupervisorGrant.self, Self.encode(given)) == given)
        #expect(grant(expires: 28_800) != nil)
        #expect(grant(expires: 28_801) == nil)
        #expect(grant(expires: 0) == nil)
        #expect(grant(expires: -60) == nil)
        #expect(grant(expires: .infinity) == nil)
        #expect(grant(expires: .nan) == nil)
        #expect(grant(uses: -1) == nil)
        #expect(grant(.messageOwnSessions(maxPerHour: 99)) == nil)
        let json = String(decoding: try Self.encode(given), as: UTF8.self)
        #expect(json.contains(#""max":2"#))
        #expect(throws: DecodingError.self) {
            try Self.decode(SupervisorGrant.self, json.replacingOccurrences(of: #""max":2"#, with: #""max":9"#))
        }
        // A scope inside its limits on a grant that is not: the grant itself is refused.
        #expect(json.contains(#""uses":1"#))
        #expect(throws: DecodingError.self) {
            try Self.decode(SupervisorGrant.self, json.replacingOccurrences(of: #""uses":1"#, with: #""uses":-1"#))
        }
    }

    @Test func aScopeIsExactlyOneKnownCase() throws {
        typealias Scope = SupervisorGrant.Scope
        #expect(try Self.decode(Scope.self, #"{"controlOwnSessions":{}}"#) == .controlOwnSessions)
        #expect(try Self.decode(Scope.self, #"{"messageOwnSessions":{"maxPerHour":3}}"#) == .messageOwnSessions(maxPerHour: 3))
        let start = #"{"startSessions":{"max":2,"modes":["rules","plan"],"worktreeOnly":false}}"#
        #expect(try Self.decode(Scope.self, start) == .startSessions(max: 2, modes: [.plan, .rules], worktreeOnly: false))
        for hostile in [
            "{}", #"{"approveEverything":{}}"#, #"{"controlOwnSessions":{},"messageOwnSessions":{"maxPerHour":3}}"#,
            #"{"messageOwnSessions":{}}"#,
            #"{"startSessions":{"max":2,"modes":["plan","plan","plan","plan","plan"],"worktreeOnly":false}}"#,
            #"{"startSessions":{"max":2,"modes":[],"worktreeOnly":false}}"#, #"{"startSessions":{"max":2,"modes":["plan"]}}"#,
            #"{"messageOwnSessions":{"maxPerHour":1e40}}"#, #""controlOwnSessions""#,
        ] {
            #expect(throws: DecodingError.self) { try Self.decode(Scope.self, hostile) }
        }
        // The modes are written in one order, whatever order the set holds them in.
        let written = String(decoding: try Self.encode(Scope.startSessions(max: 2, modes: [.rules, .plan], worktreeOnly: false)), as: UTF8.self)
        #expect(written.contains(#"["plan","rules"]"#))
    }

    // MARK: - The brain setting

    @Test func theBrainChoicesAreTheThreeOfTheSpec() throws {
        #expect(BrainChoice.allCases.map(\.rawValue) == ["apiOnly", "hybrid", "subscriptionOnly"])
        #expect(try Self.decode(BrainChoice.self, #""hybrid""#) == .hybrid)
        // A choice this version does not know is the default, the API key (AR2).
        #expect(try Self.decode(BrainChoice.self, #""fromTheFuture""#) == .apiOnly)
    }
}
