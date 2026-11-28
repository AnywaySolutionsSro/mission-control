import MCProtocol

/// What a tool call means for the timeline: a call to show, or a change to Claude's plan
/// (TodoWrite replaces the whole list; TaskCreate and TaskUpdate edit one task).
enum ClaudeToolKind: Sendable {
    case call
    case todo([PlanStep])
    case taskCreate(ClaudeTask)
    case taskUpdate(ClaudeTaskUpdate)
    /// Plan reads (TaskList, TaskGet) and plan tools with unusable input: not shown.
    case silent

    static func of(toolName: String, input: ClaudeJSON.Object) -> ClaudeToolKind {
        switch toolName {
        case "TodoWrite":
            return .todo(ClaudePlan.todoSteps(input))
        case "TaskCreate":
            return ClaudeTask(createInput: input).map(ClaudeToolKind.taskCreate) ?? .silent
        case "TaskUpdate":
            return ClaudeTaskUpdate(input: input).map(ClaudeToolKind.taskUpdate) ?? .silent
        case "TaskList", "TaskGet":
            return .silent
        default:
            return .call
        }
    }
}

enum ClaudeTaskStatus: Sendable, Equatable {
    case pending, inProgress, completed, deleted

    init?(_ value: Any?) {
        switch value as? String {
        case "pending": self = .pending
        case "in_progress": self = .inProgress
        case "completed": self = .completed
        case "deleted": self = .deleted
        default: return nil
        }
    }
}

struct ClaudeTask: Sendable, Equatable {
    var id: String?
    var title: String
    var activeTitle: String?
    var status: ClaudeTaskStatus

    init(id: String?, title: String, activeTitle: String?, status: ClaudeTaskStatus) {
        self.id = id
        self.title = title
        self.activeTitle = activeTitle
        self.status = status
    }

    init?(createInput input: ClaudeJSON.Object) {
        guard let title = ClaudePlan.title(input["subject"]) else { return nil }
        self.init(id: nil, title: title, activeTitle: ClaudePlan.title(input["activeForm"]), status: .pending)
    }
}

struct ClaudeTaskUpdate: Sendable, Equatable {
    let taskId: String
    let status: ClaudeTaskStatus?
    let title: String?
    let activeTitle: String?

    init?(input: ClaudeJSON.Object) {
        let rawId = input["taskId"] ?? input["id"] ?? input["task_id"]
        guard let taskId = ClaudeJSON.looseIdentifier(rawId) else { return nil }
        self.taskId = taskId
        self.status = ClaudeTaskStatus(input["status"])
        self.title = ClaudePlan.title(input["subject"])
        self.activeTitle = ClaudePlan.title(input["activeForm"])
    }
}

/// The task list built from TaskCreate and TaskUpdate results.
struct ClaudePlan: Sendable {
    static let maxSteps = 200
    static let maxTitleLength = 200

    private(set) var tasks: [ClaudeTask] = []

    var steps: [PlanStep] {
        tasks.map { Self.step(title: $0.title, activeTitle: $0.activeTitle, status: $0.status) }
    }

    /// Adds a created task; its id comes only from the result (`toolUseResult.task.id`).
    mutating func create(_ task: ClaudeTask, toolUseResult: Any?) {
        guard tasks.count < Self.maxSteps else { return }
        let created = (toolUseResult as? ClaudeJSON.Object)?["task"] as? ClaudeJSON.Object
        var added = task
        added.id = ClaudeJSON.looseIdentifier(created?["id"])
        tasks.append(added)
    }

    mutating func update(_ update: ClaudeTaskUpdate) {
        guard let index = tasks.firstIndex(where: { $0.id == update.taskId }) else { return }
        if update.status == .deleted {
            tasks.remove(at: index)
            return
        }
        var task = tasks[index]
        task.status = update.status ?? task.status
        task.title = update.title ?? task.title
        task.activeTitle = update.activeTitle ?? task.activeTitle
        tasks[index] = task
    }

    /// TodoWrite's `todos[{content, status, activeForm}]`: the whole list on every call.
    static func todoSteps(_ input: ClaudeJSON.Object) -> [PlanStep] {
        let todos = (input["todos"] as? [Any] ?? []).prefix(maxSteps)
        return todos.compactMap { value -> PlanStep? in
            guard let todo = value as? ClaudeJSON.Object, let title = title(todo["content"]) else { return nil }
            let status = ClaudeTaskStatus(todo["status"]) ?? .pending
            guard status != .deleted else { return nil }
            return step(title: title, activeTitle: self.title(todo["activeForm"]), status: status)
        }
    }

    static func title(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let title = TextSanitizer.plain(String(text.prefix(4 * maxTitleLength)), maxLength: maxTitleLength)
        return title.isEmpty ? nil : title
    }

    private static func step(title: String, activeTitle: String?, status: ClaudeTaskStatus) -> PlanStep {
        switch status {
        case .inProgress: return PlanStep(title: activeTitle ?? title, state: .active)
        case .completed: return PlanStep(title: title, state: .done)
        case .pending, .deleted: return PlanStep(title: title, state: .pending)
        }
    }
}
