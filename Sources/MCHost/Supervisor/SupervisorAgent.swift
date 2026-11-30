import Foundation
import MCProtocol

/// Holds budget for each request before it is sent, and settles it after. The service
/// implements it on its ledger, so no request can start that might pass the hard stop.
struct SupervisorSpendGate: Sendable {
    /// `nil` admits a request that could cost up to the amount; otherwise why it may not start.
    let reserve: @Sendable (_ worstCaseUSD: Double) async -> String?
    /// Replaces the reservation with what the request is charged (margin included).
    let settle: @Sendable (_ reservedUSD: Double, _ chargedUSD: Double, _ usage: SupervisorUsage) async -> Void
}

/// One piece of supervisor work: the prompts (untrusted content already fenced) and the
/// project the read tools are confined to (none: the run has no tools at all).
struct SupervisorTask: Sendable {
    let kind: SupervisorRunKind
    /// Why the run happens; a scheduled ideas run has its own model and cap.
    var origin: SupervisorRunOrigin = .onDemand
    let system: String
    let user: String
    let files: ProjectFiles?
    let fence: UntrustedFence
    /// The project, and its open ideas a chat run may propose a session for.
    var projectPath = ""
    var ideas: [SupervisorIdea] = []
    /// Whether the reply may carry a proposal (a project thread shows its card).
    var allowsProposals = true
    /// Whether the reply may carry a proposal the panel shows (a clean-up).
    var allowsPanelProposals = false
    /// Whether the run is one project's own, not the panel's (`ToolContext.isProjectThread`).
    var isProjectThread = false
    /// The app as the host knew it when the run started, for the app's read tools.
    var projects: [ProjectInfo] = []
    var sessions: [SessionInfo] = []
    var decisions: [DecisionRecord] = []
    var app = SupervisorAppAccess()
    /// Read-only git, the listed projects by name, the supervisor's own records and the home
    /// folder, for the tools that read them.
    var git: (any SupervisorGitReading)?
    var project: @Sendable (_ name: String) -> ProjectLookup = { _ in .unknown }
    var reads = SupervisorSelfReads()
    var home = ""

    /// The run's model and cap, by its kind and origin.
    var model: String { kind.model(origin) }
    var runCapUSD: Double { kind.runCapUSD(origin) }

    var toolContext: ToolContext {
        ToolContext(
            kind: kind, files: files, projectPath: projectPath, ideas: ideas, allowsProposals: allowsProposals,
            isProjectThread: isProjectThread, allowsPanelProposals: allowsPanelProposals, projects: projects, sessions: sessions, decisions: decisions, app: app,
            git: git, project: project, reads: reads, home: home, isWake: origin == .event)
    }
}

enum SupervisorAnswer: Equatable, Sendable {
    /// A chat reply may carry what it proposes (from a mutating tool).
    case text(String, action: ThreadAction? = nil)
    /// The input of `submit_ideas`, not yet validated.
    case ideas(JSONValue)
}

enum SupervisorAgentError: Error, Equatable, Sendable {
    case missingAPIKey
    /// The budget refused a request.
    case refused(String)
    /// The next request could take the run past its own cap.
    case runCap
    case api(AnthropicError)
    case noAnswer(String)
}

/// The supervisor's model loop over the Messages API: a request, the tools it asks for
/// (run through `SupervisorTools.registry`, results fenced as untrusted), and again, at most
/// the run kind's `maxRequests` times. A mutating tool only leaves a proposal on the reply. The last
/// request may call no tool; an ideas run must answer through `submit_ideas`. A request is
/// the last one too when no further request would fit the run's cap (`isLast`), so a run
/// answers with what it has instead of failing on its cap. Tool calls spend the run's
/// `RunAllowance`; the tool definitions and the conversation so far are marked for the
/// API's prompt cache.
struct SupervisorAgent: Sendable {
    let client: AnthropicClient
    let keys: any APIKeyProvider

    /// What a run does as it goes, for a thread's draft: a request begins (its text replaces
    /// any text before it), text arrives, a tool call runs.
    enum Progress: Sendable, Equatable {
        case request
        case text(String)
        case tool(name: String, ToolState)
    }

    /// Why a run that was cancelled before a request sent nothing.
    static let stopped = "the turn was stopped"

    /// Runs the task. With `progress`, its requests are streamed when the client can, and
    /// what happens is reported as it happens. A cancelled task sends no further request: it
    /// ends before reserving one, so a turn stopped before it started spends nothing.
    func run(
        _ task: SupervisorTask, gate: SupervisorSpendGate, progress: (@Sendable (Progress) -> Void)? = nil
    ) async -> Result<SupervisorAnswer, SupervisorAgentError> {
        guard let key = await keys.apiKey(), APIKeyCheck.isUsable(key) else { return .failure(.missingAPIKey) }
        let price = ModelPrice.of(task.model)
        let streams = progress != nil && client.canStream
        var messages: [JSONValue] = [Self.message("user", .string(task.user))]
        var spent = 0.0
        var allowance = RunAllowance(kind: task.kind)
        var proposal: ThreadAction?
        for request in 1...task.kind.maxRequests {
            let (body, worst) = Self.next(task, messages: messages, request: request, spent: spent, price: price, stream: streams)
            guard spent + worst <= task.runCapUSD else { return .failure(.runCap) }
            if let error = await Self.admit(worst, gate: gate) { return .failure(error) }
            progress?(.request)
            let response: MessagesResponse
            let sent = streams
                ? await client.stream(body, apiKey: key) { progress?(.text($0)) }
                : StreamedReply(result: await client.send(body, apiKey: key), charge: nil)
            switch sent.result {
            case .failure(let error):
                let (charged, usage) = Self.failedCharge(
                    error, sent.charge, worst: worst, price: price, maxTokens: task.kind.maxTokens)
                await gate.settle(worst, charged, usage)
                return .failure(.api(error))
            case .success(let answer):
                response = answer
                let charged = price.cost(answer.usage) * BudgetPolicy.costMargin
                await gate.settle(worst, charged, answer.usage)
                spent += charged
            }
            let uses = response.content.filter { $0["type"]?.stringValue == "tool_use" }
            if task.kind == .ideas, let submit = uses.first(where: { $0["name"]?.stringValue == SupervisorTools.submitIdeas }) {
                return .success(.ideas(submit["input"] ?? .null))
            }
            guard response.stopReason == "tool_use", !uses.isEmpty else {
                return Self.finalAnswer(task.kind, response, proposal: proposal)
            }
            let results = await Self.toolResults(uses, task: task, allowance: &allowance, proposal: &proposal, progress: progress)
            // A reply that only proposed needs no further request.
            if proposal != nil, uses.allSatisfy(Self.isProposal) {
                return Self.finalAnswer(task.kind, response, proposal: proposal)
            }
            messages.append(Self.message("assistant", .array(response.content)))
            messages.append(Self.message("user", .array(results)))
        }
        return .failure(.noAnswer("the model kept calling tools"))
    }

    /// Whether a request is sent as the run's last: number `maxRequests` (the kind's own), or
    /// one after which no request as costly would still fit the cap. Usually it then is the last: the model can only
    /// answer (or submit ideas), though a reply that still asks for tools gets another round
    /// while the cap allows.
    static func isLast(request: Int, maxRequests: Int, spent: Double, worst: Double, cap: Double) -> Bool {
        request == maxRequests || spent + 2 * worst > cap
    }

    /// The next request's body and the most it could cost (margin included).
    private static func next(
        _ task: SupervisorTask, messages: [JSONValue], request: Int, spent: Double, price: ModelPrice, stream: Bool
    ) -> (body: Data, worst: Double) {
        let worst = { (body: Data) in
            price.worstCase(requestBytes: body.count, maxTokens: task.kind.maxTokens) * BudgetPolicy.costMargin
        }
        let probe = body(task, messages: messages, last: false, stream: stream)
        guard isLast(
            request: request, maxRequests: task.kind.maxRequests, spent: spent, worst: worst(probe), cap: task.runCapUSD)
        else {
            return (probe, worst(probe))
        }
        let last = body(task, messages: messages, last: true, stream: stream)
        return (last, worst(last))
    }

    /// Reserves the next request; nil when it may be sent. A turn stopped before it reserved,
    /// or while it did, sends nothing and is charged nothing.
    private static func admit(_ worst: Double, gate: SupervisorSpendGate) async -> SupervisorAgentError? {
        guard !Task.isCancelled else { return .noAnswer(stopped) }
        if let reason = await gate.reserve(worst) { return .refused(reason) }
        guard !Task.isCancelled else {
            await gate.settle(worst, 0, SupervisorUsage())
            return .noAnswer(stopped)
        }
        return nil
    }

    /// What a request that gave no answer is charged, margin included and never more than
    /// its reservation. A stream that ended part way: exactly what it reported once it gave
    /// its final output count; before that its input with the worst-case output (`maxTokens`);
    /// without an input count its reservation. Otherwise no response, or one that cannot be
    /// read, may have been billed in full; a refusal was not billed.
    static func failedCharge(
        _ error: AnthropicError, _ charge: StreamCharge?, worst: Double, price: ModelPrice, maxTokens: Int
    ) -> (usd: Double, usage: SupervisorUsage) {
        switch charge {
        case .usage(let usage)?:
            return (min(price.cost(usage) * BudgetPolicy.costMargin, worst), usage)
        case .input(var usage)?:
            usage.outputTokens = max(usage.outputTokens, maxTokens)
            return (min(price.cost(usage) * BudgetPolicy.costMargin, worst), usage)
        case .reservation?:
            return (worst, SupervisorUsage())
        case nil:
            let unknown = error == .transport || { if case .badResponse = error { true } else { false } }()
            return (unknown ? worst : 0, SupervisorUsage())
        }
    }

    /// A tool call's name for an activity line: a registered tool's own name, else "tool".
    /// The model's text never reaches the line.
    static func toolName(_ use: JSONValue) -> String {
        guard let name = use["name"]?.stringValue, SupervisorTools.registry.tool(named: name) != nil else { return "tool" }
        return name
    }

    /// Shown when a reply proposed something and said nothing else.
    static let proposalText = "Here is a session you can start. Pick how much it may do, and it starts."
    static let logoProposalText = "Here are images that could be this project's logo. Pick one to set it."
    static let replyProposalText = "Here is a message for that session. Send it if it says what you want."
    static let cleanupProposalText = "Here is what can be removed. Nothing is removed until you confirm."
    static let gitActionProposalText = "Here is a git action you can review. Nothing runs until you confirm it."
    static let noteProposalText = "Here is a note I can keep for this project. It is saved only if you save it."
    static let sessionControlProposalText = "Here is what I suggest for that session. Nothing happens until you click."
    static let decisionReviewProposalText = "Here is that request. The decision is yours."
    static let planProposalText = "Here is a plan. It is saved only if you save it."
    static let batchProposalText = "Here are sessions you can start. Pick which, and they start."
    static let retireNoteProposalText = "Here is a note I think is out of date. Nothing changes until you confirm."
    static let grantProposalText = "Here is a grant you could give. Nothing is granted until you confirm it."
    static let configChangeProposalText = "Here is a change to the agents' config. Nothing is written until you apply it."
    static let hookTestProposalText = "Here is a test of that hook. It runs on the Studio only if you run it."

    static func defaultText(for action: ThreadAction) -> String {
        switch action {
        case .startSession, .startBrief, .unknown: proposalText
        case .savePlan: planProposalText
        case .startBriefs: batchProposalText
        case .retireNote: retireNoteProposalText
        case .giveGrant: grantProposalText
        case .chooseProjectLogo: logoProposalText
        case .replyToSession: replyProposalText
        case .cleanUp: cleanupProposalText
        case .gitAction: gitActionProposalText
        case .saveNote: noteProposalText
        case .sessionControl: sessionControlProposalText
        case .reviewDecision: decisionReviewProposalText
        case .configChange: configChangeProposalText
        case .hookTest: hookTestProposalText
        }
    }

    private static func finalAnswer(_ kind: SupervisorRunKind, _ response: MessagesResponse, proposal: ThreadAction?)
        -> Result<SupervisorAnswer, SupervisorAgentError>
    {
        guard kind != .ideas else { return .failure(.noAnswer("no ideas were submitted")) }
        let text = response.content.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }
            .joined(separator: "\n")
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let proposal {
            return .success(.text(empty ? defaultText(for: proposal) : text, action: proposal))
        }
        guard !empty else {
            return .failure(.noAnswer("empty answer (\(SupervisorText.line(response.stopReason, maxBytes: 40)))"))
        }
        return .success(.text(text))
    }

    private static func isProposal(_ use: JSONValue) -> Bool {
        use["name"]?.stringValue.flatMap(SupervisorTools.registry.tool(named:))?.isReadOnly == false
    }

    static let proposedNote = "proposed: the user sees a card and decides; nothing has happened yet"

    /// The results of one reply's tool calls, in order: at most `maxCallsPerResponse` run,
    /// each reported to `progress` as it starts and ends; the rest are refused.
    private static func toolResults(
        _ uses: [JSONValue], task: SupervisorTask, allowance: inout RunAllowance, proposal: inout ThreadAction?,
        progress: (@Sendable (Progress) -> Void)?
    ) async -> [JSONValue] {
        var results: [JSONValue] = []
        for (index, use) in uses.enumerated() {
            guard index < SupervisorTools.maxCallsPerResponse else {
                results.append(result(use, task: task, text: SupervisorTools.tooManyCalls, isError: true))
                continue
            }
            let name = toolName(use)
            progress?(.tool(name: name, .running))
            let result = await toolResult(use, task: task, allowance: &allowance, proposal: &proposal)
            progress?(.tool(name: name, result["is_error"] == .bool(true) ? .refused : .finished))
            results.append(result)
        }
        return results
    }

    /// Runs one tool call through the registry. Of the proposals a reply makes, the first
    /// valid one is kept.
    private static func toolResult(
        _ use: JSONValue, task: SupervisorTask, allowance: inout RunAllowance, proposal: inout ThreadAction?
    ) async -> JSONValue {
        let name = use["name"]?.stringValue ?? ""
        let (text, isError): (String, Bool)
        switch await SupervisorTools.registry.call(
            name, input: use["input"] ?? .null, context: task.toolContext, allowance: &allowance)
        {
        case .text(let output):
            (text, isError) = (output, false)
        case .refused(let reason):
            (text, isError) = (reason, true)
        case .proposal(let action) where proposal == nil:
            proposal = action
            (text, isError) = (proposedNote, false)
        case .proposal:
            (text, isError) = ("refused: one proposal per reply", true)
        }
        return result(use, task: task, text: text, isError: isError)
    }

    /// One `tool_result` block: the text fenced as untrusted, named after the tool.
    private static func result(_ use: JSONValue, task: SupervisorTask, text: String, isError: Bool) -> JSONValue {
        let name = use["name"]?.stringValue ?? ""
        return .object([
            "type": .string("tool_result"),
            "tool_use_id": use["id"] ?? .string(""),
            "content": .string(task.fence.wrap("tool \(SupervisorText.line(name, maxBytes: 40))", text)),
            "is_error": .bool(isError),
        ])
    }

    private static func message(_ role: String, _ content: JSONValue) -> JSONValue {
        .object(["role": .string(role), "content": content])
    }

    /// The request body. The last request of a run may not call tools: an ideas run must
    /// call `submit_ideas`, any other must answer in text.
    /// With `caching`, the definitions and, when a later request can read it, the conversation
    /// carry a cache breakpoint.
    /// With `stream`, the answer is asked for as server-sent events (`AnthropicClient.stream`).
    static func body(
        _ task: SupervisorTask, messages: [JSONValue], last: Bool, caching: Bool = cachesPrompt, stream: Bool = false
    ) -> Data {
        let choice: JSONValue = switch (last, task.kind) {
        case (false, _): .object(["type": .string("auto")])
        case (true, .ideas): .object(["type": .string("tool"), "name": .string(SupervisorTools.submitIdeas)])
        case (true, _): .object(["type": .string("none")])
        }
        var fields: [String: JSONValue] = [
            "model": .string(task.model),
            "max_tokens": .number(Double(task.kind.maxTokens)),
            "system": .string(task.system),
        ]
        if stream { fields["stream"] = .bool(true) }
        // A run with nothing to call (an ideas run without a project aside) is sent without tools.
        let tools = SupervisorTools.registry.definitions(in: task.toolContext)
        // Writing to the cache costs more than reading it; it pays only when a later request
        // reads it. A run offered no tool of its own (at most `submit_ideas`) makes one request,
        // and none follows the last request, so neither caches the conversation.
        let cachesRun = caching && !SupervisorTools.registry.offered(in: task.toolContext).isEmpty
        fields["messages"] = .array(cachesRun && !last ? cached(messages) : messages)
        if let lastTool = tools.last {
            fields["tools"] = .array(cachesRun ? tools.dropLast() + [withBreakpoint(lastTool)] : tools)
            fields["tool_choice"] = choice
        }
        let body: JSONValue = .object(fields)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try! encoder.encode(body)
    }

    // MARK: - Prompt caching

    /// Whether requests carry cache breakpoints at all: the one switch that turns prompt
    /// caching off (spec R3), should the API refuse the field.
    static let cachesPrompt = true

    /// The API's prompt-cache marker. At most two are set per request: on the last tool
    /// definition (the definitions are the same in every request of a run) and, when a later
    /// request can read it, on the newest message's last block (the conversation so far).
    static let cacheBreakpoint: JSONValue = .object(["type": .string("ephemeral")])

    /// The messages with a breakpoint on the newest one's last block; a text content becomes
    /// one text block for that.
    static func cached(_ messages: [JSONValue]) -> [JSONValue] {
        guard case .object(var newest)? = messages.last else { return messages }
        switch newest["content"] {
        // An empty text cannot be a text block (the API refuses one); it is left as it is.
        case .string(let text)? where !text.isEmpty:
            newest["content"] = .array([withBreakpoint(.object(["type": .string("text"), "text": .string(text)]))])
        case .array(let blocks)? where !blocks.isEmpty:
            newest["content"] = .array(blocks.dropLast() + [withBreakpoint(blocks[blocks.count - 1])])
        default:
            return messages
        }
        return messages.dropLast() + [.object(newest)]
    }

    /// The block (an object) marked as a cache breakpoint.
    static func withBreakpoint(_ block: JSONValue) -> JSONValue {
        guard case .object(var fields) = block else { return block }
        fields["cache_control"] = cacheBreakpoint
        return .object(fields)
    }
}
