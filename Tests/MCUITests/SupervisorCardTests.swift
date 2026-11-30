import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// A6: the plan, brief, batch, retire and note cards. Each acts on the host's record by its id,
/// once, and only once everything it would act on was shown in full.
@MainActor
struct SupervisorCardTests {
    typealias A = AssistantFixtures

    static func longPlan(steps count: Int = 40, goal: UUID? = nil) -> PlanDraft {
        PlanDraft(
            goalId: goal, goalTitle: "Cut cold start under a second", projectPath: A.path,
            steps: (1...count).map { DraftStep(title: "Step \($0)", workflow: .implement, dependsOn: $0 > 1 ? [$0 - 2] : []) },
            baseRevision: goal == nil ? nil : 3)
    }

    @Test func aPlanCardShowsEveryStepBeforeSaveWorks() throws {
        let message = A.message(1, .savePlan(Self.longPlan()))
        let (model, sent) = A.page([message])
        let record = try #require(model.proposalRecord(messageId: message.id))
        guard case .plan(let plan)? = model.assistantCard(messageId: message.id, action: message.action) else {
            Issue.record("expected a plan card")
            return
        }
        #expect(plan.rows.count == 40 && plan.needsExpanding && plan.showAllTitle == "Show all (40)")
        #expect(plan.shownRows(opened: false).count == GoalPlanCardModel.collapsedRows)
        #expect(!model.canAct(.plan(plan), id: record.id))
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent).isEmpty)
        model.openPayload(record.id)
        #expect(model.canAct(.plan(plan), id: record.id) && plan.shownRows(opened: true).count == 40)
        model.actOnCard(record.id)
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: record.id)])
        #expect(model.availability(of: record) == .sending)
        // The host's answer: done, and the card says so.
        model.apply(.proposalUpdated(record.with(state: .done, doneBy: .user)))
        #expect(model.availability(of: model.proposalRecord(messageId: message.id)) == .past(.done))
        #expect(PlanCard.countText(plan) == "40 steps")
    }

    @Test func aPlanCardForAnExistingGoalShowsTheDifference() throws {
        let steps = A.plan.steps
        // Keeps step 4 first (it was 4th), changes step 1's title, adds one, leaves out 2, 3 and 5.
        let draft = PlanDraft(
            goalId: A.goalId, goalTitle: "Ship the Supervisor brain", projectPath: A.path,
            steps: [
                DraftStep(stepId: steps[3].id, title: "SessionBrain", workflow: .implement),
                DraftStep(stepId: steps[0].id, title: "Probe the channel", workflow: .research),
                DraftStep(title: "Write the docs", workflow: .free, dependsOn: [0]),
            ],
            baseRevision: 3)
        let card = GoalPlanCardModel(draft, current: A.plan)
        #expect(card.rows.map(\.change) == [.moved(from: 4), .changed, .added])
        #expect(card.removed == ["MCP adapter over the registry", "Review step 2", "Settings"])
        #expect(card.rows[2].dependsOn == [1] && !card.isNewGoal && card.intact)
        #expect(PlanCard.countText(card) == "3 steps · 3 removed")
        #expect(PlanStepLine.facts(card.rows[2]) == "free · after 1")
        #expect(PlanStepLine.change(.moved(from: 4))?.text == "Was 4" && PlanStepLine.change(.kept) == nil)
        let kept = GoalPlanCardModel(PlanDraft(
            goalId: A.goalId, goalTitle: "x", projectPath: A.path,
            steps: [DraftStep(stepId: steps[0].id, title: steps[0].title, workflow: .research)], baseRevision: 3), current: A.plan)
        #expect(kept.rows.map(\.change) == [.kept])
        // A hidden character anywhere in the plan: shown cleaned, never saved.
        let hidden = GoalPlanCardModel(PlanDraft(
            goalId: nil, goalTitle: "Go", projectPath: nil, steps: [DraftStep(title: "a\u{200B}b", workflow: .free)], baseRevision: nil),
            current: nil)
        #expect(!hidden.intact && hidden.rows[0].change == nil && PlanCard.countText(hidden) == "1 step")
        // Tag characters or a variation selector in a goal's title, a step's title or its note.
        for text in ["Go\u{E0041}", "Go\u{FE0F}", "Go\u{E01EF}"] {
            let drafts = [
                PlanDraft(goalId: nil, goalTitle: text, projectPath: nil, steps: [DraftStep(title: "a", workflow: .free)], baseRevision: nil),
                PlanDraft(goalId: nil, goalTitle: "Go", projectPath: nil, steps: [DraftStep(title: text, workflow: .free)], baseRevision: nil),
                PlanDraft(goalId: nil, goalTitle: "Go", projectPath: nil, steps: [DraftStep(title: "a", note: text, workflow: .free)], baseRevision: nil),
            ]
            for draft in drafts { #expect(!GoalPlanCardModel(draft, current: nil).intact) }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aBriefCardShowsTheHostsFactsAndStartsThatBriefWithPresence() async throws {
        let brief = A.brief("Plan the adapter", prompt: "/superpowers:writing-plans Plan the MCP adapter.", workflow: .plan, mode: .plan,
                            isolation: .sameCheckout, step: A.plan.steps[3].id)
        let message = A.message(2, .startBrief(brief))
        let signer = FakePresenceSigner()
        let (model, sent) = A.page([message], signer: signer)
        let record = try #require(model.proposalRecord(messageId: message.id))
        let card = BriefCardModel(brief)
        #expect(card.opening == "/superpowers:writing-plans" && card.intact)
        #expect(card.facts == ["Claude", "opus", "high", "plan mode", "same checkout"])
        #expect(BriefCardModel(A.brief("x", agent: nil, model: nil, effort: nil)).facts == ["Project's agent", "default model", "rules mode", "own worktree"])
        #expect(BriefCardModel(A.brief("x", agent: .codex)).facts.first == "Codex")
        #expect(BriefCardModel(A.brief("x")).opening == BriefCardModel.plainPrompt)
        // A variation selector, a run of marks past what one letter keeps, a bidi override:
        // shown cleaned, never started.
        for hidden in ["Fix it\u{FE0F}", "Fix e\u{301}\u{301}\u{301}\u{301}\u{301}", "Fix \u{202E}it"] {
            #expect(!BriefCardModel(A.brief("x", prompt: hidden)).intact, "\(hidden.unicodeScalars.map(\.value))")
        }
        #expect(!BriefCardModel(A.brief("x", model: "op\u{200B}us")).intact)
        // Tag characters and variation selectors in a title.
        for title in ["Plan\u{E0041}\u{E0042}", "Plan\u{FE0F}", "Plan\u{E0100}"] {
            #expect(!BriefCardModel(A.brief(title)).intact)
        }
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: record.id)])
        // A draft nobody asked for starts nothing; the one asked for starts the brief as shown.
        let origin = StartOrigin(proposal: record.id, brief: 0)
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "x", brief: A.brief("Other"), origin: origin))
        model.apply(.newSessionDraft(projectPath: A.path, prompt: brief.prompt, brief: brief, origin: StartOrigin(proposal: UUID(), brief: 0)))
        #expect(!model.isComposingSession)
        model.apply(.newSessionDraft(projectPath: A.path, prompt: brief.prompt, brief: brief, origin: origin))
        // Until the proof is made (`sending` holds until then); bounded by the time limit.
        #expect(model.availability(of: record) == .sending)
        while A.sentWithoutBoard(sent).count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(signer.signed == [.startBrief(proposalId: record.id, brief: 0, content: brief)])
        guard case .startSession(_, _, _, _, _, _, _, let proof?, _, _)? = A.sentWithoutBoard(sent).last else {
            Issue.record("expected the brief's start, signed")
            return
        }
        #expect(A.sentWithoutBoard(sent).last == .startSession(
            projectPath: A.path, prompt: brief.prompt, permissionMode: .plan, agent: .claude, model: "opus", effort: "high",
            isolation: nil, proof: proof, origin: origin, title: "Plan the adapter"))
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        // The same draft again starts nothing more.
        model.apply(.newSessionDraft(projectPath: A.path, prompt: brief.prompt, brief: brief, origin: origin))
        #expect(A.sentWithoutBoard(sent).count == 2 && model.availability(of: record) == .ready)
    }

    @Test func aBatchCardStartsOnlyTickedRowsAndCountsThem() throws {
        let steps = A.plan.steps
        let briefs = [A.brief("One", step: steps[3].id), A.brief("Two", isolation: .sameCheckout), A.brief("Three", mode: .plan)]
        let message = A.message(3, .startBriefs(briefs))
        let (model, sent) = A.page([message])
        let record = try #require(model.proposalRecord(messageId: message.id))
        #expect(BatchCard.startTitle(model.assistantCards.ticked(record.id, count: 3).count) == "Start selected (3)")
        model.toggleBatchRow(1, of: record.id)
        let ticked = model.assistantCards.ticked(record.id, count: 3)
        #expect(ticked == [0, 2] && BatchCard.startTitle(ticked.count) == "Start selected (2)")
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: record.id, selection: [0, 2])])
        // Each draft starts its row, once; a row not asked for starts nothing.
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "", brief: briefs[1], origin: StartOrigin(proposal: record.id, brief: 1)))
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "", brief: briefs[0], origin: StartOrigin(proposal: record.id, brief: 0)))
        #expect(model.availability(of: record) == .sending)
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "", brief: briefs[2], origin: StartOrigin(proposal: record.id, brief: 2)))
        let starts = A.sentWithoutBoard(sent).dropFirst().compactMap { message -> String? in
            guard case .startSession(_, _, _, _, _, _, _, _, let origin?, let title) = message, origin.proposalId == record.id else { return nil }
            return title
        }
        #expect(starts == ["One", "Three"] && model.availability(of: record) == .ready)
        // Every row unticked: nothing to start.
        for row in [0, 2] { model.toggleBatchRow(row, of: record.id) }
        model.toggleBatchRow(1, of: record.id)
        model.toggleBatchRow(1, of: record.id)
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent).count == 3)
        // All ticked again: no selection is sent (every row).
        for row in 0..<3 { model.toggleBatchRow(row, of: record.id) }
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent).last == .actOnProposal(id: record.id))
    }

    @Test func aRetireCardShowsTheSavedNoteBesideItsReplacement() throws {
        let note = SupervisorNote(id: Fixtures.id(990), projectPath: A.path, text: "Tests run with make test.", createdAt: Fixtures.ago(9_000))
        let unknown = A.message(5, .retireNote(noteId: UUID(), reason: "It moved.", replacement: nil))
        let message = A.message(4, .retireNote(noteId: note.id, reason: "The Makefile is gone.", replacement: "Tests run with swift test."))
        let (model, sent) = A.page([message, unknown])
        model.apply(.projectState(ProjectFixtures.state(thread: [message, unknown], notes: [note])))
        let record = try #require(model.proposalRecord(messageId: message.id))
        guard case .retire(let retire)? = model.assistantCard(messageId: message.id, action: message.action),
              case .retire(let missing)? = model.assistantCard(messageId: unknown.id, action: unknown.action) else {
            Issue.record("expected retire cards")
            return
        }
        #expect(retire.oldText == "Tests run with make test." && retire.actionTitle == "Replace note" && !retire.isGlobal)
        #expect(missing.oldText == nil && missing.actionTitle == "Retire note")
        // A note this client does not hold cannot be retired from here.
        let other = try #require(model.proposalRecord(messageId: unknown.id))
        model.actOnCard(other.id)
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: record.id)])
        // A global note is known from the panel's notes, and says so.
        let global = SupervisorNote(id: UUID(), projectPath: "", text: "Answer in English.", createdAt: Fixtures.ago(9), scope: .global)
        model.apply(.globalNotes([global]))
        let globalCard = RetireNoteCardModel(noteId: global.id, reason: "", replacement: nil, notes: model.knownNotes)
        #expect(globalCard.isGlobal && globalCard.oldText == "Answer in English.")
    }

    @Test func aNoteWithARecordIsSavedByIdWithItsKind() throws {
        let note = A.message(6, .saveNote(projectPath: A.path, text: "We ship on Fridays.", kind: .decision, reason: "Fewer weekend pages.", scope: .project))
        let (model, sent) = A.page([note])
        let record = try #require(model.proposalRecord(messageId: note.id))
        #expect(model.assistantCard(messageId: note.id, action: note.action) != nil)
        // Without a record (an older host) the note keeps its own card.
        #expect(model.assistantCard(messageId: UUID(), action: note.action) == nil)
        model.actOnCard(record.id)
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: record.id)])
        // The host refused: the card works again.
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "actOnProposal", itemId: record.id.uuidString))))
        #expect(model.availability(of: record) == .ready)
    }

    @Test func aStaleOrDisconnectedCardIsInert() throws {
        let plan = A.message(7, .savePlan(Self.longPlan(steps: 2)))
        let stale = A.message(8, .savePlan(Self.longPlan(steps: 2)))
        let (model, sent) = A.page([plan, stale], states: [.open, .stale])
        let open = try #require(model.proposalRecord(messageId: plan.id))
        let old = try #require(model.proposalRecord(messageId: stale.id))
        #expect(model.availability(of: old) == .past(.stale))
        model.actOnCard(old.id)
        model.dismissCard(old.id)
        // Disconnected: the card waits for the Studio and sends nothing.
        model.apply(.reconnecting(attempt: 1))
        #expect(model.availability(of: open) == .waiting)
        model.actOnCard(open.id)
        model.dismissCard(open.id)
        #expect(A.sentWithoutBoard(sent).isEmpty)
        // A host that does not serve the assistant: shown, never acted on; and no record yet.
        model.apply(.connected)
        model.apply(hostFeatures: [])
        #expect(model.availability(of: open) == .inert && model.availability(of: nil) == .inert)
        #expect(AssistantCardFooter.past(.dismissed, done: "Saved").0 == "Dismissed")
        #expect(AssistantCardFooter.past(.stale, done: "Saved").0 == "Out of date: ask the Supervisor again")
        // A second record for the same message is not taken; an unknown action reads stale.
        model.apply(.proposalUpdated(SupervisorProposal(id: UUID(), messageId: plan.id, action: plan.action!, state: .done)))
        #expect(model.proposalRecord(messageId: plan.id) == open)
        #expect(SupervisorProposal(id: UUID(), messageId: UUID(), action: .unknown, state: .open).state == .stale)
    }

    @Test func recordsAreBoundedAndForgetTheirCards() {
        let store = AssistantCardStore()
        let first = SupervisorProposal(id: UUID(), messageId: UUID(), action: .retireNote(noteId: UUID(), reason: "r", replacement: nil), state: .open)
        store.apply(first)
        store.opened.insert(PayloadKey(id: first.id, row: 0))
        store.focused = first.id
        store.focusedSurface = .panel
        for _ in 0..<AssistantCardStore.maxRecords {
            store.apply(SupervisorProposal(id: UUID(), messageId: UUID(), action: .retireNote(noteId: UUID(), reason: "r", replacement: nil), state: .open))
        }
        #expect(store.records.count == AssistantCardStore.maxRecords && store.records[first.messageId] == nil)
        #expect(store.opened.isEmpty && store.focused == nil && store.record(id: first.id) == nil)
        store.apply(globalNotes: (0..<100).map { SupervisorNote(id: UUID(), projectPath: "", text: "n\($0)", createdAt: Fixtures.now) })
        #expect(store.globalNotes.count == AssistantCardStore.maxGlobalNotes)
    }
}

/// The new cards and the board, drawn (light and dark). Each image is checked by eye when it
/// is recorded: every step and fact shown, "Show all" where the payload is long, buttons only
/// where the card can act.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SupervisorCardSnapshotTests {
    typealias A = AssistantFixtures

    static let longPrompt = "/superpowers:test-driven-development Build `SessionBrain`: a Claude Code process with closed hands.\n"
        + (1...12).map { "- Requirement \($0): keep the launch line fixed and check system/init." }.joined(separator: "\n")

    func cards(_ messages: [ThreadMessage], states: [SupervisorProposal.State]? = nil, notes: [SupervisorNote] = [],
               setUp: (AppModel) -> Void = { _ in }) -> some View {
        let (model, _) = A.page(messages, states: states)
        if !notes.isEmpty { model.apply(.projectState(ProjectFixtures.state(thread: messages, notes: notes))) }
        setUp(model)
        return Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(messages, id: \.id) { message in
                    if let kind = model.assistantCard(messageId: message.id, action: message.action) {
                        AssistantCard(model: model, messageId: message.id, kind: kind, surface: .project)
                    }
                }
            }
            .frame(width: 520)
        }
    }

    @Test func thePlanCardsShowEveryStepOrTheDifference() {
        let steps = A.plan.steps
        let redraft = PlanDraft(
            goalId: A.goalId, goalTitle: "Ship the Supervisor brain", projectPath: A.path,
            steps: [
                DraftStep(stepId: steps[3].id, title: "SessionBrain", workflow: .implement),
                DraftStep(stepId: steps[0].id, title: "Probe the stream-json MCP channel", note: "Record the fixture.", workflow: .research),
                DraftStep(title: "Write the docs", workflow: .free, dependsOn: [0]),
            ],
            baseRevision: 3)
        let view = cards([
            A.message(20, .savePlan(SupervisorCardTests.longPlan())), A.message(21, .savePlan(redraft)),
            A.message(22, .savePlan(SupervisorCardTests.longPlan(steps: 3))),
        ], states: [.open, .open, .done])
        assertAppearances(of: view, size: CGSize(width: 580, height: 1_180), named: "plan-cards")
    }

    @Test func aBriefCardShowsTheHostsFacts() {
        let view = cards([
            A.message(23, .startBrief(A.brief("SessionBrain", prompt: Self.longPrompt, step: A.plan.steps[3].id))),
            A.message(24, .startBrief(A.brief("Research cold start", prompt: "Research this and leave a written report.\n\nWhy is cold start slow?",
                                              workflow: .research, agent: nil, model: nil, effort: nil, mode: .plan, isolation: .sameCheckout))),
        ]) { model in
            let message = A.message(24, .startBrief(A.brief("x")))
            model.focusCard(A.record(message).id, on: .project)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 700), named: "brief-cards")
    }

    @Test func aBatchCardTicksRowsAndCountsThem() {
        let briefs = [
            A.brief("SessionBrain", step: A.plan.steps[3].id), A.brief("Settings page", isolation: .sameCheckout, step: A.plan.steps[4].id),
            A.brief("Review the adapter", prompt: Self.longPrompt, workflow: .review, mode: .plan, isolation: .sameCheckout),
        ]
        let message = A.message(25, .startBriefs(briefs))
        let view = cards([message]) { model in model.toggleBatchRow(1, of: A.record(message).id) }
        assertAppearances(of: view, size: CGSize(width: 580, height: 880), named: "batch-card")
    }

    @Test func retireAndNoteCardsAndTheirStates() {
        let note = SupervisorNote(id: Fixtures.id(991), projectPath: A.path, text: "Tests run with make test.", createdAt: Fixtures.ago(9_000))
        let view = cards([
            A.message(26, .retireNote(noteId: note.id, reason: "The Makefile is gone.", replacement: "Tests run with swift test.")),
            A.message(27, .retireNote(noteId: UUID(), reason: "It is outdated.", replacement: nil)),
            A.message(28, .saveNote(projectPath: A.path, text: "We ship on Fridays.", kind: .decision, reason: "Fewer pages.", scope: .global)),
            A.message(29, .savePlan(SupervisorCardTests.longPlan(steps: 2))),
            A.message(30, .startBrief(A.brief("Gone"))),
        ], states: [.open, .open, .open, .stale, .dismissed], notes: [note])
        assertAppearances(of: view, size: CGSize(width: 580, height: 940), named: "retire-note-cards")
    }

    @Test func theStartSheetShowsTheBriefToEdit() {
        let brief = A.brief("SessionBrain", prompt: "Build `SessionBrain` with closed hands.", step: A.plan.steps[3].id)
        let message = A.message(32, .startBrief(brief))
        let (model, _) = A.page([message])
        var draft = BriefSheetDraft(proposalId: A.record(message).id, brief: brief)
        draft.prompt += "\nAdd a test for the launch line."
        let view = BriefSheet(model: model, draft: draft)
        assertAppearances(of: view, size: CGSize(width: 560, height: 470), named: "brief-sheet")
    }

    @Test func longTitlesAndAnOpenedFortyStepPlan() {
        let long = String(repeating: "Make the supervisor's cold start fast ", count: 3)
        let title = String(long.prefix(BoardLimits.titleBytes)).trimmingCharacters(in: .whitespaces)
        let steps = (1...40).map { DraftStep(title: $0 == 2 ? title : "Step \($0)", workflow: .implement) }
        let plan = A.message(33, .savePlan(PlanDraft(goalId: nil, goalTitle: title, projectPath: A.path, steps: steps, baseRevision: nil)))
        let brief = A.message(34, .startBrief(A.brief(String(long.prefix(BoardLimits.briefTitleBytes)))))
        let view = cards([plan, brief]) { model in model.openPayload(A.record(plan).id) }
        assertAppearances(of: view, size: CGSize(width: 580, height: 1_980), named: "long-titles-open-plan")
        let (model, _) = A.page([], board: [GoalWithSteps(goal: A.goal(title), steps: [A.step(1, title: title)])])
        let board = Canvas(alignment: .top) { BoardView(model: model, projectPath: A.path).frame(width: 460) }
        assertAppearances(of: board, size: CGSize(width: 520, height: 160), named: "goals-board-long-titles")
    }

    @Test func aCardWaitsForTheStudio() {
        let view = cards([A.message(31, .savePlan(SupervisorCardTests.longPlan(steps: 2)))]) { model in
            model.apply(.reconnecting(attempt: 1))
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 260), named: "card-waiting")
    }

    @Test func theBoardShowsGoalsStepsAndTheNextStep() {
        let (model, _) = A.page([])
        let second = GoalWithSteps(goal: A.goal("Cut cold start under a second", id: Fixtures.id(902), follows: true), steps: [
            A.step(6, goal: Fixtures.id(902), title: "Measure the launch", workflow: .research, session: "s-9", derived: .running),
            A.step(7, goal: Fixtures.id(902), title: "Lazy-load the catalogs", derived: .proposed),
            A.step(8, goal: Fixtures.id(902), title: "A failed try", workflow: .debug, session: "s-8", derived: .failed),
        ])
        model.apply(.goalUpdated(second))
        let folded = GoalWithSteps(goal: A.goal("Tidy the docs", id: Fixtures.id(904)), steps: [A.step(9, goal: Fixtures.id(904))])
        model.apply(.goalUpdated(folded))
        model.toggleCollapsed(folded.id)
        model.takeBoard(row: A.plan.steps[3].id)
        let view = Canvas(alignment: .top) {
            BoardView(model: model, projectPath: A.path).frame(width: 460)
        }
        assertAppearances(of: view, size: CGSize(width: 520, height: 460), named: "goals-board")
        let empty = Models.projectPage()
        empty.apply(hostFeatures: [.supervisorAssistant])
        empty.openBoard(projectPath: A.path)
        empty.apply(.boardState([]))
        assertAppearances(of: Canvas(alignment: .top) { BoardView(model: empty, projectPath: A.path).frame(width: 460) },
                          size: CGSize(width: 520, height: 140), named: "goals-board-empty")
    }
}
