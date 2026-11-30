import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The board's tables: goals and their plans, made on first use, bounded on the way in and
/// on the way out, and changed only by a save against the plan's current revision.
@Suite struct BoardStoreTests {
    let store: Store
    let board: BoardStore
    let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        store = try Store(path: ":memory:")
        board = BoardStore(store: store)
    }

    static func step(_ title: String, _ workflow: DelegationWorkflow = .implement, after: [Int] = [], stepId: UUID? = nil)
        -> DraftStep {
        DraftStep(stepId: stepId, title: title, note: nil, workflow: workflow, dependsOn: after)
    }

    static func draft(
        _ title: String = "Ship the brain", goalId: UUID? = nil, project: String? = "/p/demo", steps: [DraftStep],
        base: Int? = nil
    ) -> PlanDraft {
        PlanDraft(goalId: goalId, goalTitle: title, projectPath: project, steps: steps, baseRevision: base)
    }

    var draft: PlanDraft {
        Self.draft(steps: [Self.step("Probe", .research), Self.step("Adapter", after: [0]), Self.step("Review", .review, after: [1])])
    }

    // MARK: - Saving

    @Test func theTablesAreMadeOnFirstUseAndAgainHarmlessly() throws {
        #expect(try BoardStore(store: store).board().isEmpty)
        #expect(try BoardStore(store: store).board().isEmpty)
        let tables = try store.rawDatabase.query(
            "SELECT name FROM sqlite_master WHERE name LIKE 'supervisor_goals%' OR name LIKE 'supervisor_steps%' ORDER BY name"
        ) { try $0.text(0) }
        #expect(tables == ["supervisor_goals", "supervisor_steps", "supervisor_steps_goal"])
    }

    @Test func savingADraftMakesTheGoalAndItsStepsInOrder() throws {
        let saved = try board.save(draft, id: id, at: t0)
        #expect(saved.steps.map(\.title) == ["Probe", "Adapter", "Review"])
        #expect(saved.goal == Goal(id: id, title: "Ship the brain", projectPath: "/p/demo", status: .active, follows: false,
                                   createdAt: t0, revision: 1))
        #expect(saved.steps.map(\.order) == [0, 1, 2])
        #expect(saved.steps.map(\.workflow) == [.research, .implement, .review])
        #expect(saved.steps[1].dependsOn == [saved.steps[0].id] && saved.steps[2].dependsOn == [saved.steps[1].id])
        #expect(saved.steps.allSatisfy { $0.goalId == id && $0.manual == .todo && $0.sessionId == nil && $0.derived == nil })
        #expect(try board.board() == [saved])
    }

    @Test func aGoalWithoutAProjectOrStepsIsKept() throws {
        let saved = try board.save(Self.draft("Cut cold start", project: nil, steps: []), id: id, at: t0)
        #expect(saved.goal.projectPath == nil && saved.steps.isEmpty)
        #expect(try board.board() == [saved])
    }

    @Test func theThirtyFirstOpenGoalIsRefused() throws {
        for index in 0..<BoardLimits.goals {
            _ = try board.save(Self.draft("Goal \(index)", steps: []), id: UUID(), at: t0)
        }
        let draft31 = Self.draft("One more", steps: [])
        #expect(throws: BoardStore.Failure.full) { try board.save(draft31, id: UUID(), at: t0) }
        // A goal marked done frees its place; reopening one past the cap is refused.
        let first = try #require(try board.board().first)
        try board.setGoal(first.id, status: .done, follows: nil)
        let freed = try board.save(draft31, id: id, at: t0)
        #expect(freed.goal.title == "One more")
        #expect(throws: BoardStore.Failure.full) { try board.setGoal(first.id, status: .active, follows: nil) }
        #expect(throws: BoardStore.Failure.full) { try board.setGoal(first.id, status: .paused, follows: nil) }
        // Closing an open goal or following one is never refused for the cap.
        try board.setGoal(freed.id, status: .dropped, follows: true)
        try board.setGoal(first.id, status: .active, follows: nil)
        #expect(try board.board().count == BoardLimits.goals + 1)
    }

    @Test func aPlanOfFortyOneStepsIsRefused() throws {
        let draft41 = Self.draft(steps: (0...BoardLimits.steps).map { Self.step("Step \($0)") })
        #expect(throws: BoardStore.Failure.full) { try board.save(draft41, id: UUID(), at: t0) }
        let draft40 = Self.draft(steps: (1...BoardLimits.steps).map { Self.step("Step \($0)") })
        #expect(try board.save(draft40, id: id, at: t0).steps.count == BoardLimits.steps)
        #expect(try board.board().count == 1)
    }

    @Test func aDependencyCycleIsRefused() throws {
        let cyclic = Self.draft(steps: [Self.step("A", after: [2]), Self.step("B", after: [0]), Self.step("C", after: [1])])
        #expect(throws: BoardStore.Failure.cycle) { try board.save(cyclic, id: UUID(), at: t0) }
        let onItself = Self.draft(steps: [Self.step("A", after: [0])])
        #expect(throws: BoardStore.Failure.cycle) { try board.save(onItself, id: UUID(), at: t0) }
        for outside in [-1, 1, Int.max, Int.min] {
            let dangling = Self.draft(steps: [Self.step("A", after: [outside])])
            #expect(throws: BoardStore.Failure.cycle) { try board.save(dangling, id: UUID(), at: t0) }
        }
        #expect(try board.board().isEmpty)
        // A diamond is not a cycle, and a repeated dependency counts once.
        let diamond = Self.draft(steps: [
            Self.step("A"), Self.step("B", after: [0, 0]), Self.step("C", after: [0]), Self.step("D", after: [2, 1]),
        ])
        let saved = try board.save(diamond, id: id, at: t0)
        #expect(saved.steps[1].dependsOn == [saved.steps[0].id])
        #expect(saved.steps[3].dependsOn == [saved.steps[2].id, saved.steps[1].id])
    }

    @Test func titlesAreCleanedAndCut() throws {
        let dirty = Self.draft(
            "  Ship\u{202E} it\n", steps: [
                DraftStep(title: "Probe\u{202E} the\nchannel\u{0}", note: " Read\u{200B} §5\r\nthen write ", workflow: .research),
                DraftStep(title: String(repeating: "é", count: 100), note: "\u{200B} \n", workflow: .plan),
                DraftStep(title: "-\u{1B}[2J ship 🚀 e\u{301}", note: String(repeating: "n", count: 600), workflow: .free),
            ])
        let saved = try board.save(dirty, id: id, at: t0)
        #expect(saved.goal.title == "Ship it")
        #expect(saved.steps[0].title == "Probe the channel")
        #expect(saved.steps[0].note == "Read §5\nthen write")
        #expect(saved.steps[1].title.utf8.count <= BoardLimits.titleBytes && saved.steps[1].title.hasSuffix(SupervisorText.ellipsis))
        #expect(saved.steps[1].note == nil)
        #expect(saved.steps[2].title == "-[2J ship 🚀 e\u{301}")
        #expect(saved.steps[2].note.map { $0.utf8.count <= BoardLimits.noteBytes } == true)
        #expect(try board.board() == [saved])
    }

    @Test func anEmptyTitleIsRefused() throws {
        for blank in ["", " \n\t", "\u{200B}\u{202E}\u{0}"] {
            #expect(throws: BoardStore.Failure.empty) { try board.save(Self.draft(blank, steps: []), id: UUID(), at: t0) }
            #expect(throws: BoardStore.Failure.empty) {
                try board.save(Self.draft(steps: [Self.step("A"), Self.step(blank)]), id: UUID(), at: t0)
            }
        }
        #expect(try board.board().isEmpty)
    }

    @Test func aProjectPathOutOfBoundsIsRefused() throws {
        for path in ["", String(repeating: "p", count: BoardLimits.pathBytes + 1), "/p/\u{202E}x"] {
            #expect(throws: BoardStore.Failure.tooLong) { try board.save(Self.draft(project: path, steps: []), id: UUID(), at: t0) }
        }
    }

    @Test func aTimeOutOfRangeIsAStoreError() throws {
        for seconds in [-1, Double.infinity, Double.nan] {
            #expect(throws: StoreError.self) {
                try board.save(draft, id: UUID(), at: Date(timeIntervalSince1970: seconds))
            }
        }
    }

    // MARK: - Saving a new version

    @Test func aDraftMadeAgainstAnOlderRevisionIsRefused() throws {
        let first = try board.save(draft, id: id, at: t0)
        let current = Self.draft(goalId: id, steps: [Self.step("Probe")], base: 1)
        _ = try board.save(current, id: UUID(), at: t0)
        let staleDraft = Self.draft(goalId: id, steps: [Self.step("Other")], base: 1)
        #expect(throws: BoardStore.Failure.changed) { try board.save(staleDraft, id: UUID(), at: t0) }
        let noBase = Self.draft(goalId: id, steps: [Self.step("Other")], base: nil)
        #expect(throws: BoardStore.Failure.changed) { try board.save(noBase, id: UUID(), at: t0) }
        let ahead = Self.draft(goalId: id, steps: [Self.step("Other")], base: 3)
        #expect(throws: BoardStore.Failure.changed) { try board.save(ahead, id: UUID(), at: t0) }
        #expect(try board.board().first?.goal.revision == 2)
        #expect(first.goal.revision == 1)
    }

    @Test func aNewVersionKeepsTheStepsItNamesWithTheirStateAndDropsTheRest() throws {
        let first = try board.save(draft, id: id, at: t0)
        let (probe, adapter) = (first.steps[0], first.steps[1])
        try board.setManual(.done, step: probe.id)
        try board.link(step: adapter.id, sessionId: "s-1")
        // A new status raises the revision too.
        try board.setGoal(id, status: .paused, follows: true)
        let next = Self.draft("Ship the brain, v2", goalId: id, steps: [
            Self.step("Adapter, renamed", after: [1], stepId: adapter.id), Self.step("Probe", stepId: probe.id),
            Self.step("Ship", stepId: probe.id), Self.step("Docs", stepId: UUID()),
        ], base: 4)
        let saved = try board.save(next, id: UUID(), at: t0.addingTimeInterval(60))
        #expect(saved.goal == Goal(id: id, title: "Ship the brain, v2", projectPath: "/p/demo", status: .paused, follows: true,
                                   createdAt: t0, revision: 5))
        #expect(saved.steps.map(\.title) == ["Adapter, renamed", "Probe", "Ship", "Docs"])
        #expect(saved.steps[0].id == adapter.id && saved.steps[0].sessionId == "s-1" && saved.steps[0].manual == .todo)
        #expect(saved.steps[1].id == probe.id && saved.steps[1].manual == .done)
        #expect(saved.steps[0].dependsOn == [probe.id])
        // A step named twice is kept once; a step id the goal does not have is a new step.
        #expect(Set(saved.steps.map(\.id)).count == 4)
        #expect(saved.steps[2].manual == .todo && saved.steps[3].sessionId == nil)
        #expect(!saved.steps.contains { $0.id == first.steps[2].id })
        #expect(try board.board() == [saved])
    }

    @Test func aStepOfAnotherGoalIsNotTakenOver() throws {
        let other = try board.save(Self.draft("Other", steps: [Self.step("Theirs")]), id: UUID(), at: t0)
        try board.link(step: other.steps[0].id, sessionId: "s-9")
        _ = try board.save(draft, id: id, at: t0)
        let grab = Self.draft(goalId: id, steps: [Self.step("Mine", stepId: other.steps[0].id)], base: 1)
        let saved = try board.save(grab, id: UUID(), at: t0)
        #expect(saved.steps[0].id != other.steps[0].id && saved.steps[0].sessionId == nil)
        let theirs = try #require(try board.board().first { $0.id == other.id })
        #expect(theirs.steps == other.with(sessionId: "s-9").steps && theirs.goal.revision == 2)
    }

    @Test func aDraftForAnUnknownGoalOrAnotherProjectIsRefused() throws {
        #expect(throws: BoardStore.Failure.unknownGoal) {
            try board.save(Self.draft(goalId: UUID(), steps: [], base: 0), id: UUID(), at: t0)
        }
        _ = try board.save(draft, id: id, at: t0)
        for project in ["/p/other", nil] {
            #expect(throws: BoardStore.Failure.unknownGoal) {
                try board.save(Self.draft(goalId: id, project: project, steps: [], base: 1), id: UUID(), at: t0)
            }
        }
    }

    @Test func aRevisionAtItsLimitIsNotSavedAgain() throws {
        _ = try board.save(draft, id: id, at: t0)
        try store.rawDatabase.execute("UPDATE supervisor_goals SET revision = ?", [.int(Int64.max)])
        #expect(throws: BoardStore.Failure.changed) {
            try board.save(Self.draft(goalId: id, steps: [], base: Int.max), id: UUID(), at: t0)
        }
        // A step's edit leaves it there rather than overflow.
        try board.setManual(.done, step: try #require(try board.board().first?.steps.first).id)
        #expect(try board.board().first?.goal.revision == Int.max)
    }

    @Test func openGoalsAreReadBeforeOldClosedOnes() throws {
        // 500 closed goals, 12 newer closed ones, then one open goal made earliest of all.
        let db = store.rawDatabase
        try BoardStore.makeSchema(db)
        for index in 0..<512 {
            try db.execute(
                "INSERT INTO supervisor_goals (id, title, project_path, status, follows, created_at, revision) VALUES (?, ?, NULL, ?, 0, ?, 1)",
                [.text(UUID().uuidString), .text("Closed \(index)"), .text(index % 2 == 0 ? "done" : "dropped"),
                 .real(t0.timeIntervalSince1970 + Double(index + 1))])
        }
        let open = try board.save(draft, id: id, at: t0)
        let read = try board.board()
        #expect(read.count == BoardStore.maxReadGoals)
        #expect(read.first == open && read.first?.steps.count == 3)
        // The oldest closed goal is the one left out; the rest are oldest first.
        #expect(!read.contains { $0.goal.title == "Closed 0" })
        #expect(read.dropFirst().map(\.goal.title) == (1..<512).map { "Closed \($0)" })
        // The open goal can be redrafted.
        let next = try board.save(Self.draft(goalId: id, steps: [Self.step("Again")], base: 1), id: UUID(), at: t0)
        #expect(next.goal.revision == 2 && next.steps.map(\.title) == ["Again"])
    }

    // MARK: - The user's edits

    @Test func theUserSetsAStepAndLinksASession() throws {
        let saved = try board.save(draft, id: id, at: t0)
        try board.setManual(.skipped, step: saved.steps[2].id)
        try board.link(step: saved.steps[0].id, sessionId: "s-1")
        let read = try #require(try board.board().first)
        #expect(read.steps[2].manual == .skipped && read.steps[0].sessionId == "s-1")
        // Each edit of a step raises the revision, so a card drafted before it is stale.
        #expect(read.goal.revision == 3)
        #expect(throws: BoardStore.Failure.changed) {
            try board.save(Self.draft(goalId: id, steps: [Self.step("Other")], base: 1), id: UUID(), at: t0)
        }
        #expect(throws: BoardStore.Failure.unknownStep) { try board.setManual(.done, step: UUID()) }
        #expect(throws: BoardStore.Failure.unknownStep) { try board.link(step: UUID(), sessionId: "s-1") }
    }

    @Test func aSessionIdOutOfBoundsIsNotLinked() throws {
        let saved = try board.save(draft, id: id, at: t0)
        for bad in ["", String(repeating: "s", count: BoardLimits.idBytes + 1), "s-\u{202E}1", "s\n1"] {
            #expect(throws: BoardStore.Failure.tooLong) { try board.link(step: saved.steps[0].id, sessionId: bad) }
        }
        #expect(try board.board().first?.steps[0].sessionId == nil)
    }

    @Test func theUserSetsAndRemovesAGoal() throws {
        _ = try board.save(draft, id: id, at: t0)
        try board.setGoal(id, status: nil, follows: true)
        try board.setGoal(id, status: nil, follows: nil)
        #expect(try board.board().first?.goal.follows == true)
        #expect(throws: BoardStore.Failure.unknownGoal) { try board.setGoal(UUID(), status: .done, follows: nil) }
        #expect(throws: BoardStore.Failure.unknownGoal) { try board.setGoal(UUID(), status: nil, follows: nil) }
        try board.remove(goal: id)
        #expect(try board.board().isEmpty)
        #expect(try store.rawDatabase.query("SELECT COUNT(*) FROM supervisor_steps") { $0.int(0) } == [0])
        #expect(throws: BoardStore.Failure.unknownGoal) { try board.remove(goal: id) }
    }

    @Test func goalsAreReadOldestFirst() throws {
        let later = try board.save(Self.draft("Later", steps: []), id: UUID(), at: t0.addingTimeInterval(10))
        let earlier = try board.save(Self.draft("Earlier", steps: []), id: id, at: t0)
        #expect(try board.board().map(\.id) == [earlier.id, later.id])
    }

    // MARK: - Reading rows a hand could have changed

    @Test func rowsOutsideTheirBoundsAreLeftOutOrCut() throws {
        let saved = try board.save(draft, id: id, at: t0)
        let db = store.rawDatabase
        let long = String(repeating: "x", count: 4_000)
        try db.execute("UPDATE supervisor_goals SET title = ?, status = 'archived', revision = -4", [.text(long)])
        try db.execute("UPDATE supervisor_steps SET manual = 'blocked', session_id = ? WHERE position = 0", [.text(long)])
        try db.execute("UPDATE supervisor_steps SET workflow = 'deploy' WHERE position = 1")
        try db.execute("UPDATE supervisor_steps SET depends_on = ? WHERE position = 2", [.text("nonsense \(UUID().uuidString)")])
        let read = try #require(try board.board().first)
        #expect(read.goal.title.utf8.count <= BoardLimits.titleBytes && read.goal.status == .paused && read.goal.revision == 0)
        #expect(read.steps.map(\.title) == ["Probe", "Review"])
        #expect(read.steps[0].manual == .todo && read.steps[0].sessionId == nil)
        #expect(read.steps[1].dependsOn.isEmpty && read.steps[1].id == saved.steps[2].id)
        #expect(read.isWithinLimits && read.goal.isWithinLimits && read.steps.allSatisfy(\.isWithinLimits))
    }

    @Test func unreadableGoalsAndStepsAreLeftOut() throws {
        _ = try board.save(draft, id: id, at: t0)
        _ = try board.save(Self.draft("Second", steps: [Self.step("Kept")]), id: UUID(), at: t0.addingTimeInterval(1))
        let db = store.rawDatabase
        try db.execute("UPDATE supervisor_goals SET id = 'not-a-uuid' WHERE title = 'Second'")
        try db.execute("UPDATE supervisor_goals SET project_path = ? WHERE id = ?",
                       [.text(String(repeating: "p", count: BoardLimits.pathBytes + 1)), .text(id.uuidString)])
        #expect(try board.board().isEmpty)
        try db.execute("UPDATE supervisor_goals SET project_path = '/p/demo', created_at = ?", [.real(-5)])
        #expect(try board.board().isEmpty)
        try db.execute("UPDATE supervisor_goals SET created_at = ?, title = ''", [.real(t0.timeIntervalSince1970)])
        #expect(try board.board().isEmpty)
        try db.execute("UPDATE supervisor_goals SET title = 'Back'")
        try db.execute("UPDATE supervisor_steps SET id = 'x' WHERE title = 'Probe'")
        try db.execute("UPDATE supervisor_steps SET title = '\u{200B}' WHERE title = 'Adapter'")
        let read = try board.board()
        #expect(read.map(\.goal.title) == ["Back"] && read[0].steps.map(\.title) == ["Review"])
    }

    @Test func aGoalReadsAtMostFortySteps() throws {
        let saved = try board.save(Self.draft(steps: (1...BoardLimits.steps).map { Self.step("S\($0)") }), id: id, at: t0)
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_steps (id, goal_id, position, title, note, workflow, depends_on, manual, session_id) "
                + "VALUES (?, ?, 99, 'Extra', NULL, 'free', '', 'todo', NULL)", [.text(UUID().uuidString), .text(id.uuidString)])
        #expect(try board.board().first?.steps == saved.steps)
    }

    @Test func aGoalWhoseStoredStatusIsUnknownReadsAsPausedAndCanBeReopened() throws {
        let saved = try board.save(draft, id: id, at: t0)
        try store.rawDatabase.execute("UPDATE supervisor_goals SET status = 'someday' WHERE id = ?", [.text(saved.goal.id.uuidString)])
        try board.setGoal(saved.goal.id, status: .active, follows: nil)
        #expect(try board.board().first?.goal.status == .active)
    }
}

extension GoalWithSteps {
    /// The same plan with every step linked to `sessionId`.
    func with(sessionId: String) -> GoalWithSteps {
        GoalWithSteps(goal: goal, steps: steps.map {
            GoalStep(id: $0.id, goalId: $0.goalId, order: $0.order, title: $0.title, note: $0.note, workflow: $0.workflow,
                     dependsOn: $0.dependsOn, manual: $0.manual, sessionId: sessionId, derived: $0.derived)
        })
    }
}
