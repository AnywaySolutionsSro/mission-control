import Foundation
import MCProtocol

/// The seam between the Supervisor and whatever model process answers for it ("the brain").
/// `SupervisorService` owns threads, storage, proposals and the budget; a brain only turns
/// one prompt into events. A brain cannot act: the only things it is handed besides text are
/// a `ToolContext`, whose tools read or propose and nothing else, and the run's spend gate.
///
/// One brain serves a service for its whole life, one turn per thread at a time.
protocol SupervisorBrain: Sendable {
    /// One turn: the prompt in, a stream of events out. The stream ends after `.finished` or
    /// `.failed`; ending without either is a failure (`BrainEvent.answer`).
    ///
    /// A brain that spends money sends its last event only after every request of the turn is
    /// settled through `input.gate`. So a reader that reads to the end may finish the run.
    /// A reader that stops early gets no such promise, which is why the service never does:
    /// it stops a turn only through `cancel(thread:)`.
    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent>
    /// Stops the turn in flight for `thread`, if any. The turn still ends with its own last
    /// event (`.failed`, or `.finished` when it had already answered), after settling.
    func cancel(thread: ThreadKey) async
}

/// Which conversation a turn belongs to.
enum ThreadKey: Hashable, Sendable {
    /// The supervisor panel's thread, tied to no project.
    case global
    /// One project's thread, by the project's path.
    case project(String)
    case doctor
    /// The daily or weekly briefing's turn (`SupervisorService+Briefing`), kept by no thread.
    case briefing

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
    /// The run's budget: every request that costs money is reserved here before it is sent
    /// and settled after. It belongs to this turn's run only.
    let gate: SupervisorSpendGate
    /// Whether the turn reports its text and tool calls as they happen (`.textDelta`,
    /// `.activity`): only a turn the user is waiting for in a thread.
    var streams = false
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
    /// A new request of the turn began: the text streamed before it is not the answer.
    case restart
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
    /// `onProgress` sees the text deltas, restarts and activity as they come.
    static func answer(
        of events: AsyncStream<BrainEvent>, onProgress: @Sendable (BrainEvent) async -> Void = { _ in }
    ) async -> Result<SupervisorAnswer, BrainFailure> {
        var proposal: ThreadAction?
        var ideas: JSONValue?
        for await event in events {
            switch event {
            case .restart, .textDelta, .activity:
                await onProgress(event)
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
    init(_ task: SupervisorTask, thread: ThreadKey, origin: SupervisorRunOrigin, gate: SupervisorSpendGate) {
        self.init(
            thread: thread, kind: task.kind, origin: origin,
            prompt: BrainPrompt(system: task.system, user: task.user, fence: task.fence), tools: task.toolContext, gate: gate)
    }
}

extension SupervisorTask {
    /// The task the API agent runs for `turn`: the same prompt, tool context and origin.
    init(_ turn: BrainTurn) {
        let tools = turn.tools
        self.init(
            kind: turn.kind, system: turn.prompt.system, user: turn.prompt.user, files: tools.files, fence: turn.prompt.fence,
            projectPath: tools.projectPath, ideas: tools.ideas, allowsProposals: tools.allowsProposals,
            allowsPanelProposals: tools.allowsPanelProposals, isProjectThread: tools.isProjectThread, projects: tools.projects,
            sessions: tools.sessions, decisions: tools.decisions, app: tools.app, git: tools.git, project: tools.project,
            reads: tools.reads, home: tools.home)
        // The origin picks the run's model and cap (a scheduled ideas run is cheaper).
        origin = turn.origin
    }
}
