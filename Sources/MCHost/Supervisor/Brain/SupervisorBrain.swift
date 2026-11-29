import Foundation
import MCProtocol

/// The seam between the Supervisor and whatever model process answers for it ("the brain").
/// `SupervisorService` owns threads, storage, proposals and the budget; a brain only turns
/// one prompt into events. A brain cannot act: the only thing it is handed besides text is a
/// `ToolContext`, whose tools read or propose and nothing else.
protocol SupervisorBrain: Sendable {
    /// One turn: the prompt in, a stream of events out. The stream ends after `.finished` or
    /// `.failed`; ending without either is a failure (`BrainEvent.answer`).
    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent>
    /// Stops the turn in flight for `thread`, if any.
    func cancel(thread: ThreadKey) async
}

/// The brain the service uses for one run, given that run's spend gate.
typealias BrainSource = @Sendable (SupervisorSpendGate) -> any SupervisorBrain

/// Which conversation a turn belongs to.
enum ThreadKey: Hashable, Sendable {
    /// The supervisor panel's thread, tied to no project.
    case global
    /// One project's thread, by the project's path.
    case project(String)
    case doctor

    /// The key of the thread stored under `projectPath` (`ThreadMessage.globalThread` for the panel's).
    init(projectPath: String) {
        self = projectPath == ThreadMessage.globalThread ? .global : .project(projectPath)
    }
}

/// What a turn is asked: the system rules, the user's side (untrusted content already
/// fenced), and the fence tool results are wrapped in.
struct BrainPrompt: Sendable {
    let system: String
    let user: String
    let fence: UntrustedFence
}

struct BrainTurn: Sendable {
    let thread: ThreadKey
    let kind: SupervisorRunKind
    let origin: SupervisorRunOrigin
    let prompt: BrainPrompt
    /// Everything the turn's tool calls may see.
    let tools: ToolContext
}

/// What a tool call is doing, for an activity line. Never the tool's output.
enum ToolState: String, Sendable, Equatable {
    case running, finished, refused
}

/// What a turn cost.
enum BrainUsage: Sendable, Equatable {
    /// Estimated dollars charged to the API key, margin included.
    case dollars(Double)
}

/// Why a turn produced no answer.
enum BrainFailure: Error, Sendable, Equatable {
    case missingKey
    /// The budget refused a request; the reason is the budget's own line.
    case budget(String)
    /// The next request could take the run past its own cap.
    case runCap
    case api(AnthropicError)
    case noAnswer(String)
}

enum BrainEvent: Sendable, Equatable {
    case textDelta(String)
    case activity(toolName: String, state: ToolState)
    /// Something the brain proposes. Only a proposal: it reaches the user as a card.
    case proposal(ThreadAction)
    /// The input of `submit_ideas`, not yet validated (an ideas turn only).
    case ideas(JSONValue)
    case finished(text: String, usage: BrainUsage)
    case failed(BrainFailure)
}

extension BrainEvent {
    static let stoppedEarly = "the supervisor stopped before it answered"

    /// One turn's events folded into the answer the service stores. Text deltas and activity
    /// are not kept (the whole text comes with `.finished`). Of the proposals, the first is
    /// kept, and an `.unknown` one never. Nothing after `.finished` or `.failed` is read; a
    /// stream that ends without either is a failure.
    static func answer(of events: AsyncStream<BrainEvent>) async -> Result<SupervisorAnswer, BrainFailure> {
        var proposal: ThreadAction?
        var ideas: JSONValue?
        for await event in events {
            switch event {
            case .textDelta, .activity:
                continue
            case .proposal(let action):
                if proposal == nil, action != .unknown { proposal = action }
            case .ideas(let value):
                ideas = value
            case .finished(let text, _):
                if let ideas { return .success(.ideas(ideas)) }
                return .success(.text(text, action: proposal))
            case .failed(let failure):
                return .failure(failure)
            }
        }
        return .failure(.noAnswer(stoppedEarly))
    }
}

extension BrainTurn {
    /// The turn that asks what `task` asks, with the tools `task` gives.
    init(_ task: SupervisorTask, thread: ThreadKey, origin: SupervisorRunOrigin) {
        self.init(
            thread: thread, kind: task.kind, origin: origin,
            prompt: BrainPrompt(system: task.system, user: task.user, fence: task.fence), tools: task.toolContext)
    }
}

extension SupervisorTask {
    /// The task the API agent runs for `turn`: the same prompt and the same tool context.
    init(_ turn: BrainTurn) {
        let tools = turn.tools
        self.init(
            kind: turn.kind, system: turn.prompt.system, user: turn.prompt.user, files: tools.files, fence: turn.prompt.fence,
            projectPath: tools.projectPath, ideas: tools.ideas, allowsProposals: tools.allowsProposals,
            allowsPanelProposals: tools.allowsPanelProposals, isProjectThread: tools.isProjectThread, projects: tools.projects,
            sessions: tools.sessions, decisions: tools.decisions, app: tools.app, git: tools.git, project: tools.project,
            reads: tools.reads, home: tools.home)
    }
}
