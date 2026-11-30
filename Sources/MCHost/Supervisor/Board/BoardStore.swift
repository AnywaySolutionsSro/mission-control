import Foundation
import MCProtocol

/// The board: the user's goals and their plans, in the host's SQLite store. Not a numbered
/// migration (AR17): every method first runs `schema`, which is idempotent.
///
/// A plan changes only through `save`, which a user's click asks for. The model never calls
/// it: its `propose_plan` tool yields a card (`PlanTools`). Every title is one cleaned line of
/// at most `BoardLimits.titleBytes` bytes, a note at most `noteBytes`, a plan at most
/// `BoardLimits.steps` steps whose dependencies form no cycle, and at most `BoardLimits.goals`
/// goals are open. Reads are bounded the same way, so a table edited by hand cannot hand a
/// run or a client more.
struct BoardStore: Sendable {
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_goals (
            id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL,
            project_path TEXT,
            status TEXT NOT NULL,
            follows INTEGER NOT NULL,
            created_at REAL NOT NULL,
            revision INTEGER NOT NULL
        ) STRICT
        """,
        """
        CREATE TABLE IF NOT EXISTS supervisor_steps (
            id TEXT PRIMARY KEY NOT NULL,
            goal_id TEXT NOT NULL,
            position INTEGER NOT NULL,
            title TEXT NOT NULL,
            note TEXT,
            workflow TEXT NOT NULL,
            depends_on TEXT NOT NULL,
            manual TEXT NOT NULL,
            session_id TEXT
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_steps_goal ON supervisor_steps (goal_id, position)",
        // The user's order of goals (`order(goals:)`); a goal with no row comes after those with one.
        "CREATE TABLE IF NOT EXISTS supervisor_goal_order (goal_id TEXT PRIMARY KEY NOT NULL, rank INTEGER NOT NULL) STRICT",
    ]

    /// Why a change was not made.
    enum Failure: Error, Equatable {
        /// `BoardLimits.goals` goals are open already, or the plan has more than `BoardLimits.steps` steps.
        case full
        /// A project path or a session id is empty, over its bound, or holds hidden characters.
        case tooLong
        /// No such goal, or a draft names it with another project.
        case unknownGoal
        /// No such step.
        case unknownStep
        /// The draft was made against a revision of the plan that is not the current one.
        case changed
        /// A dependency points back at its own step, through others or directly, or outside the plan.
        case cycle
        /// A title is empty once cleaned.
        case empty
        /// An order that leaves out a goal of its project.
        case partialOrder
    }

    /// Goals read back: every open goal (at most `BoardLimits.goals`, unless rows were edited
    /// by hand), then the newest closed ones up to this count.
    static let maxReadGoals = 512
    /// Seconds since 1970 a goal's time may be. A row outside it is left out; `save` refuses it.
    static let validTimes = 0...Date.distantFuture.timeIntervalSince1970
    /// The statuses that count against `BoardLimits.goals`.
    static let closed: Set<Goal.Status> = [.done, .dropped]
    static let closedNames = closed.map(\.rawValue).sorted()

    let store: Store
    /// Ids of new steps.
    let makeId: @Sendable () -> UUID

    init(store: Store, makeId: @escaping @Sendable () -> UUID = UUID.init) {
        self.store = store
        self.makeId = makeId
    }

    /// Every open goal and the newest closed ones (at most `maxReadGoals` in all), presented
    /// oldest first, each with its plan in order. Rows that do not read (an id
    /// that is not a UUID, a time out of range, a title empty once cleaned, an unknown
    /// workflow) are left out; a dependency on a step the plan does not hold is dropped.
    func board() throws -> [GoalWithSteps] {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try Self.board(db)
        }
    }

    /// Saves the draft, cleaned (`checked`), in one transaction with the checks: a new goal
    /// with id `id`, or a new version of the goal the draft names, whose `baseRevision` must
    /// be the plan's current revision. A new version keeps the steps it names by `stepId`,
    /// with their manual status and session, and drops the rest. `at` is a new goal's time.
    func save(_ draft: PlanDraft, id: UUID, at: Date) throws -> GoalWithSteps {
        let plan = try Self.checked(draft)
        guard Self.validTimes.contains(at.timeIntervalSince1970) else { throw StoreError.invalid("goal time out of range") }
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                if let goalId = plan.goalId { return try replace(db, plan, goalId: goalId) }
                return try create(db, plan, id: id, at: at)
            }
        }
    }

    /// The user's own mark on a step. Raises the goal's revision.
    func setManual(_ status: ManualStatus, step: UUID) throws {
        try changeStep(step, "manual = ?", .text(status.rawValue))
    }

    /// Links the session started for a step. Its id is 1 to `BoardLimits.idBytes` bytes with
    /// no hidden characters, else `.tooLong`. Raises the goal's revision.
    func link(step: UUID, sessionId: String) throws {
        guard Self.isBoundedId(sessionId, maxBytes: BoardLimits.idBytes) else { throw Failure.tooLong }
        try changeStep(step, "session_id = ?", .text(sessionId))
    }

    /// Changes a goal's status, its "Follow" switch, or both (nil leaves one as it is). A
    /// different status raises the goal's revision.
    /// Reopening a closed goal is refused (`.full`) while `BoardLimits.goals` are open.
    func setGoal(_ id: UUID, status: Goal.Status?, follows: Bool?) throws {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                let current = try db.query("SELECT status FROM supervisor_goals WHERE id = ?", [.text(id.uuidString)]) {
                    Goal.Status(rawValue: try $0.text(0)) ?? .fallback
                }
                guard let was = current.first else { throw Failure.unknownGoal }
                if let status, Self.closed.contains(was), !Self.closed.contains(status), try Self.openGoals(db) >= BoardLimits.goals {
                    throw Failure.full
                }
                try db.execute(
                    // A new status raises the revision (it stays at `Int64.max` rather than overflow), so a
                    // plan drafted before a goal was closed or reopened is `.changed`.
                    """
                    UPDATE supervisor_goals SET status = coalesce(?1, status), follows = coalesce(?2, follows),
                        revision = revision + (?1 IS NOT NULL AND ?1 != status AND revision < ?4)
                    WHERE id = ?3
                    """,
                    [status.map { .text($0.rawValue) } ?? .null, follows.map { .int($0 ? 1 : 0) } ?? .null, .text(id.uuidString),
                     .int(Int64.max)])
            }
        }
    }

    /// Removes a goal and its plan.
    func remove(goal: UUID) throws {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                let removed: [Void] = try db.query("DELETE FROM supervisor_goals WHERE id = ? RETURNING id", [.text(goal.uuidString)]) { _ in () }
                guard !removed.isEmpty else { throw Failure.unknownGoal }
                try db.execute("DELETE FROM supervisor_steps WHERE goal_id = ?", [.text(goal.uuidString)])
                try db.execute("DELETE FROM supervisor_goal_order WHERE goal_id = ?", [.text(goal.uuidString)])
            }
        }
    }

    /// The user's order of goals: `ids` (1 to `BoardLimits.orderedGoals`, each once, every open
    /// goal of one project, or of no project) take the ranks 0, 1, …, in one transaction. Closed
    /// goals are not ordered. `.unknownGoal` for an id the board does not hold or a list that
    /// mixes projects; `.partialOrder` for one that names a closed goal or leaves an open one out.
    func order(goals ids: [UUID]) throws {
        guard (1...BoardLimits.orderedGoals).contains(ids.count), Set(ids).count == ids.count else { throw Failure.unknownGoal }
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                // A goal of no project reads as "", which no project path is.
                var paths: Set<String> = []
                for id in ids {
                    let found = try db.query("SELECT project_path FROM supervisor_goals WHERE id = ?", [.text(id.uuidString)]) {
                        try $0.optionalText(0) ?? ""
                    }
                    guard let path = found.first else { throw Failure.unknownGoal }
                    paths.insert(path)
                }
                guard paths.count == 1, let path = paths.first else { throw Failure.unknownGoal }
                // The open goals of that project, each named: a closed goal is not ordered.
                let closed = Self.closedNames
                let open = try db.query(
                    """
                    SELECT id FROM supervisor_goals WHERE coalesce(project_path, '') = ?
                    AND status NOT IN (\(Self.placeholders(closed.count)))
                    """, [.text(path)] + closed.map(SQLValue.text)) { try $0.text(0) }
                guard Set(open) == Set(ids.map(\.uuidString)) else { throw Failure.partialOrder }
                for (rank, id) in ids.enumerated() {
                    try db.execute(
                        "INSERT INTO supervisor_goal_order (goal_id, rank) VALUES (?, ?) ON CONFLICT (goal_id) DO UPDATE SET rank = excluded.rank",
                        [.text(id.uuidString), .int(Int64(rank))])
                }
            }
        }
    }

    // MARK: - Writing

    private func create(_ db: SQLiteDatabase, _ plan: PlanDraft, id: UUID, at: Date) throws -> GoalWithSteps {
        guard try Self.openGoals(db) < BoardLimits.goals else { throw Failure.full }
        let goal = Goal(id: id, title: plan.goalTitle, projectPath: plan.projectPath, status: .active, follows: false,
                        createdAt: at, revision: 1)
        try db.execute(
            "INSERT INTO supervisor_goals (id, title, project_path, status, follows, created_at, revision) VALUES (?, ?, ?, ?, 0, ?, 1)",
            [.text(id.uuidString), .text(goal.title), goal.projectPath.map(SQLValue.text) ?? .null, .text(goal.status.rawValue),
             .real(at.timeIntervalSince1970)])
        return GoalWithSteps(goal: goal, steps: try insertSteps(db, plan, goalId: id, kept: [:]))
    }

    private func replace(_ db: SQLiteDatabase, _ plan: PlanDraft, goalId: UUID) throws -> GoalWithSteps {
        guard let current = try Self.board(db, id: goalId).first, current.goal.projectPath == plan.projectPath else {
            throw Failure.unknownGoal
        }
        let old = current.goal
        guard plan.baseRevision == old.revision, old.revision < Int.max else { throw Failure.changed }
        let goal = Goal(id: goalId, title: plan.goalTitle, projectPath: old.projectPath, status: old.status, follows: old.follows,
                        createdAt: old.createdAt, revision: old.revision + 1)
        try db.execute("UPDATE supervisor_goals SET title = ?, revision = ? WHERE id = ?",
                       [.text(goal.title), .int(Int64(goal.revision)), .text(goalId.uuidString)])
        try db.execute("DELETE FROM supervisor_steps WHERE goal_id = ?", [.text(goalId.uuidString)])
        let kept = Dictionary(firstOfEachKey: current.steps.map { ($0.id, $0) })
        return GoalWithSteps(goal: goal, steps: try insertSteps(db, plan, goalId: goalId, kept: kept))
    }

    /// Inserts the plan's steps. A step keeps the id, manual status and session of the step of
    /// `kept` its `stepId` names, the first time it is named; any other step is new.
    private func insertSteps(_ db: SQLiteDatabase, _ plan: PlanDraft, goalId: UUID, kept: [UUID: GoalStep]) throws -> [GoalStep] {
        var used = Set<UUID>()
        let ids = plan.steps.map { draft -> UUID in
            guard let id = draft.stepId, kept[id] != nil, used.insert(id).inserted else { return makeId() }
            return id
        }
        return try plan.steps.enumerated().map { index, draft in
            let old = kept[ids[index]]
            let step = GoalStep(
                id: ids[index], goalId: goalId, order: index, title: draft.title, note: draft.note, workflow: draft.workflow,
                dependsOn: draft.dependsOn.map { ids[$0] }, manual: old?.manual ?? .todo, sessionId: old?.sessionId, derived: nil)
            try db.execute(
                """
                INSERT INTO supervisor_steps (id, goal_id, position, title, note, workflow, depends_on, manual, session_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [.text(step.id.uuidString), .text(goalId.uuidString), .int(Int64(index)), .text(step.title),
                 step.note.map(SQLValue.text) ?? .null, .text(step.workflow.rawValue),
                 .text(step.dependsOn.map(\.uuidString).joined(separator: " ")), .text(step.manual.rawValue),
                 step.sessionId.map(SQLValue.text) ?? .null])
            return step
        }
    }

    /// Changes one step and raises its goal's revision, so a draft made before the change is
    /// refused (`.changed`). A revision at `Int64.max` stays there; `save` refuses it.
    private func changeStep(_ step: UUID, _ assignment: String, _ value: SQLValue) throws {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                let goals = try db.query(
                    "UPDATE supervisor_steps SET \(assignment) WHERE id = ? RETURNING goal_id", [value, .text(step.uuidString)]
                ) { try $0.text(0) }
                guard let goal = goals.first else { throw Failure.unknownStep }
                try db.execute(
                    "UPDATE supervisor_goals SET revision = revision + 1 WHERE id = ? AND revision < ?",
                    [.text(goal), .int(Int64.max)])
            }
        }
    }

    private static func openGoals(_ db: SQLiteDatabase) throws -> Int {
        Int(try db.query(
            "SELECT COUNT(*) FROM supervisor_goals WHERE status NOT IN (\(placeholders(closedNames.count)))",
            closedNames.map(SQLValue.text)) { $0.int(0) }[0])
    }

    /// `count` bound-value markers, comma-separated.
    static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }

    static func makeSchema(_ db: SQLiteDatabase) throws {
        for statement in schema {
            try db.execute(statement)
        }
    }
}

// MARK: - The checks a plan passes before it is stored

extension BoardStore {
    /// The draft as it would be stored: every title one cleaned line of at most
    /// `BoardLimits.titleBytes` bytes, every note cleaned text of at most `noteBytes` (none
    /// when nothing is left), every step's dependencies without repeats. Throws `.full` for
    /// more than `BoardLimits.steps` steps, `.empty` for a title empty once cleaned,
    /// `.tooLong` for a project path out of bounds, and `.cycle` for a dependency on the step
    /// itself, outside the draft, or around a loop.
    static func checked(_ draft: PlanDraft) throws -> PlanDraft {
        guard draft.steps.count <= BoardLimits.steps else { throw Failure.full }
        let title = cleanTitle(draft.goalTitle)
        guard !title.isEmpty else { throw Failure.empty }
        if let path = draft.projectPath, !isBoundedId(path, maxBytes: BoardLimits.pathBytes) { throw Failure.tooLong }
        let steps = try draft.steps.enumerated().map { index, step in
            let title = cleanTitle(step.title)
            guard !title.isEmpty else { throw Failure.empty }
            let dependsOn = unique(step.dependsOn)
            guard dependsOn.allSatisfy({ draft.steps.indices.contains($0) && $0 != index }) else { throw Failure.cycle }
            return DraftStep(stepId: step.stepId, title: title, note: cleanNote(step.note), workflow: step.workflow, dependsOn: dependsOn)
        }
        guard !hasCycle(steps.map(\.dependsOn)) else { throw Failure.cycle }
        return PlanDraft(goalId: draft.goalId, goalTitle: title, projectPath: draft.projectPath, steps: steps,
                         baseRevision: draft.baseRevision)
    }

    /// One line (`SupervisorText.line`) of at most `BoardLimits.titleBytes` bytes.
    static func cleanTitle(_ text: String) -> String {
        SupervisorText.line(text, maxBytes: BoardLimits.titleBytes)
    }

    /// `SupervisorText.clean`, trimmed, at most `BoardLimits.noteBytes` bytes; nil when empty.
    static func cleanNote(_ text: String?) -> String? {
        guard let text else { return nil }
        let cleaned = SupervisorText.clean(text, maxBytes: Int.max).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : SupervisorText.bounded(cleaned, maxBytes: BoardLimits.noteBytes)
    }

    /// 1 to `maxBytes` bytes, with no hidden characters, newline or tab.
    static func isBoundedId(_ text: String, maxBytes: Int) -> Bool {
        (1...maxBytes).contains(text.utf8.count) && !SupervisorText.hasHiddenScalars(text)
            && !text.unicodeScalars.contains { $0 == "\n" || $0 == "\t" }
    }

    /// True unless the steps can be ordered so that each comes after what it depends on.
    /// `dependsOn[i]` holds positions in `dependsOn`, each in range.
    static func hasCycle(_ dependsOn: [[Int]]) -> Bool {
        var waiting = dependsOn.map(\.count)
        var dependents = Array(repeating: [Int](), count: dependsOn.count)
        for (index, needs) in dependsOn.enumerated() {
            for need in needs { dependents[need].append(index) }
        }
        var ready = waiting.indices.filter { waiting[$0] == 0 }
        var ordered = 0
        while let next = ready.popLast() {
            ordered += 1
            for dependent in dependents[next] {
                waiting[dependent] -= 1
                if waiting[dependent] == 0 { ready.append(dependent) }
            }
        }
        return ordered != dependsOn.count
    }

    private static func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }
}

// MARK: - Reading rows a hand could have changed

extension BoardStore {
    /// Bytes of a dependency list read back: `BoardLimits.steps` UUIDs and their spaces.
    static let maxDependencyCharacters = BoardLimits.steps * 37

    /// The goals read back: every open goal first, then the newest closed ones, at most
    /// `maxReadGoals`, or (with `id`) only that goal. Presented oldest first.
    static func board(_ db: SQLiteDatabase, id: UUID? = nil) throws -> [GoalWithSteps] {
        let chosen = selection(id: id)
        let goals = try readGoals(db, chosen)
        var steps = [UUID: [GoalStep]]()
        for row in try readSteps(db, chosen) {
            steps[row.goalId, default: []].append(row)
        }
        return goals.map { goal in GoalWithSteps(goal: goal, steps: tidy(steps[goal.id] ?? [])) }
    }

    /// The ids of the goals a read takes, as SQL and its values: rows whose time is in
    /// `validTimes`, open goals first (an unknown status counts as open), then the newest.
    private static func selection(id: UUID?) -> (sql: String, values: [SQLValue]) {
        let times: [SQLValue] = [.real(validTimes.lowerBound), .real(validTimes.upperBound)]
        if let id {
            return ("SELECT id FROM supervisor_goals WHERE created_at BETWEEN ? AND ? AND id = ?", times + [.text(id.uuidString)])
        }
        let closed = closedNames
        return ("""
            SELECT id FROM supervisor_goals WHERE created_at BETWEEN ? AND ?
            ORDER BY status IN (\(placeholders(closed.count))), created_at DESC, rowid DESC LIMIT ?
            """, times + closed.map(SQLValue.text) + [.int(Int64(maxReadGoals))])
    }

    private static func readGoals(_ db: SQLiteDatabase, _ chosen: (sql: String, values: [SQLValue])) throws -> [Goal] {
        try db.query(
            """
            SELECT id, substr(title, 1, ?), substr(project_path, 1, ?), status, follows, created_at, revision
            FROM supervisor_goals LEFT JOIN supervisor_goal_order ON goal_id = id WHERE id IN (\(chosen.sql))
            ORDER BY rank IS NULL, rank, created_at, supervisor_goals.rowid
            """,
            [.int(Int64(BoardLimits.titleBytes + 1)), .int(Int64(BoardLimits.pathBytes + 1))] + chosen.values
        ) { row -> Goal? in
            let title = cleanTitle(try row.text(1))
            let path = try row.optionalText(2)
            guard let id = UUID(uuidString: try row.text(0)), !title.isEmpty,
                  path.map({ isBoundedId($0, maxBytes: BoardLimits.pathBytes) }) ?? true else { return nil }
            return Goal(
                id: id, title: title, projectPath: path, status: Goal.Status(rawValue: try row.text(3)) ?? .fallback,
                follows: row.int(4) != 0, createdAt: Date(timeIntervalSince1970: row.real(5)), revision: Int(max(0, row.int(6))))
        }.compactMap { $0 }
    }

    /// At most `BoardLimits.steps` rows per goal, in order, of the goals `chosen` names.
    private static func readSteps(_ db: SQLiteDatabase, _ chosen: (sql: String, values: [SQLValue])) throws -> [GoalStep] {
        try db.query(
            """
            SELECT id, goal_id, title, note, workflow, depends_on, manual, session_id FROM (
                SELECT id, goal_id, substr(title, 1, ?) AS title, substr(note, 1, ?) AS note, workflow,
                       substr(depends_on, 1, ?) AS depends_on, manual, substr(session_id, 1, ?) AS session_id,
                       position, rowid AS ordinal,
                       row_number() OVER (PARTITION BY goal_id ORDER BY position, rowid) AS rank
                FROM supervisor_steps WHERE goal_id IN (\(chosen.sql))
            ) WHERE rank <= ? ORDER BY goal_id, position, ordinal
            """,
            [.int(Int64(BoardLimits.titleBytes + 1)), .int(Int64(BoardLimits.noteBytes + 1)), .int(Int64(maxDependencyCharacters)),
             .int(Int64(BoardLimits.idBytes + 1))] + chosen.values + [.int(Int64(BoardLimits.steps))]
        ) { row -> GoalStep? in
            let title = cleanTitle(try row.text(2))
            guard let id = UUID(uuidString: try row.text(0)), let goalId = UUID(uuidString: try row.text(1)), !title.isEmpty,
                  let workflow = DelegationWorkflow(rawValue: try row.text(4)) else { return nil }
            let session = try row.optionalText(7).flatMap { isBoundedId($0, maxBytes: BoardLimits.idBytes) ? $0 : nil }
            return GoalStep(
                id: id, goalId: goalId, order: 0, title: title, note: cleanNote(try row.optionalText(3)), workflow: workflow,
                dependsOn: try row.text(5).split(separator: " ").compactMap { UUID(uuidString: String($0)) },
                manual: ManualStatus(rawValue: try row.text(6)) ?? .fallback, sessionId: session, derived: nil)
        }.compactMap { $0 }
    }

    /// The plan's steps numbered in order, each depending only on other steps it holds, once.
    private static func tidy(_ steps: [GoalStep]) -> [GoalStep] {
        let held = Set(steps.map(\.id))
        return steps.enumerated().map { index, step in
            GoalStep(
                id: step.id, goalId: step.goalId, order: index, title: step.title, note: step.note, workflow: step.workflow,
                dependsOn: unique(step.dependsOn.filter { held.contains($0) && $0 != step.id }), manual: step.manual,
                sessionId: step.sessionId, derived: nil)
        }
    }
}
