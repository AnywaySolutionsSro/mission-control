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
    let system: String
    let user: String
    let files: ProjectFiles?
    let fence: UntrustedFence
    /// The project, and its open ideas a chat run may propose a session for.
    var projectPath = ""
    var ideas: [SupervisorIdea] = []
}

enum SupervisorAnswer: Equatable, Sendable {
    /// A chat reply may carry what it proposes (from `propose_session`).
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

/// The supervisor's model loop over the Messages API: a request, the read tools it asks
/// for (run here, results fenced as untrusted), and again, at most `maxRequests` times. The
/// last request may call no read tool; an ideas run must answer through `submit_ideas`.
struct SupervisorAgent: Sendable {
    let client: AnthropicClient
    let keys: any APIKeyProvider

    func run(_ task: SupervisorTask, gate: SupervisorSpendGate) async -> Result<SupervisorAnswer, SupervisorAgentError> {
        guard let key = await keys.apiKey(), APIKeyCheck.isUsable(key) else { return .failure(.missingAPIKey) }
        let price = ModelPrice.of(task.kind.model)
        var messages: [JSONValue] = [Self.message("user", .string(task.user))]
        var spent = 0.0
        var remaining = SupervisorTools.maxRunBytes
        var proposal: ThreadAction?
        for request in 1...SupervisorRunKind.maxRequests {
            let body = Self.body(task, messages: messages, last: request == SupervisorRunKind.maxRequests)
            let worst = price.worstCase(requestBytes: body.count, maxTokens: task.kind.maxTokens) * BudgetPolicy.costMargin
            guard spent + worst <= task.kind.runCapUSD else { return .failure(.runCap) }
            if let reason = await gate.reserve(worst) { return .failure(.refused(reason)) }
            let response: MessagesResponse
            switch await client.send(body, apiKey: key) {
            case .failure(let error):
                // No response, or one we cannot read: it may have been billed in full.
                let unknown = error == .transport || { if case .badResponse = error { true } else { false } }()
                await gate.settle(worst, unknown ? worst : 0, SupervisorUsage())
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
            var results: [JSONValue] = []
            for (index, use) in uses.enumerated() {
                results.append(index < SupervisorTools.maxCallsPerResponse
                    ? Self.toolResult(use, task: task, remaining: &remaining, proposal: &proposal)
                    : Self.result(use, task: task, text: SupervisorTools.tooManyCalls, isError: true))
            }
            // A reply that only proposed a session needs no further request.
            if proposal != nil, uses.allSatisfy(Self.isProposal) {
                return Self.finalAnswer(task.kind, response, proposal: proposal)
            }
            messages.append(Self.message("assistant", .array(response.content)))
            messages.append(Self.message("user", .array(results)))
        }
        return .failure(.noAnswer("the model kept calling tools"))
    }

    /// Shown when a reply proposed a session and said nothing else.
    static let proposalText = "Here is a session you can start. Pick how much it may do, and it starts."

    private static func finalAnswer(_ kind: SupervisorRunKind, _ response: MessagesResponse, proposal: ThreadAction?)
        -> Result<SupervisorAnswer, SupervisorAgentError>
    {
        guard kind != .ideas else { return .failure(.noAnswer("no ideas were submitted")) }
        let text = response.content.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }
            .joined(separator: "\n")
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let proposal {
            return .success(.text(empty ? proposalText : text, action: proposal))
        }
        guard !empty else {
            return .failure(.noAnswer("empty answer (\(SupervisorText.line(response.stopReason, maxBytes: 40)))"))
        }
        return .success(.text(text))
    }

    private static func isProposal(_ use: JSONValue) -> Bool {
        use["name"]?.stringValue == SessionProposal.tool
    }

    /// Runs one tool call: a read tool, or (in a chat run) `propose_session`, of which the
    /// first valid call is kept.
    private static func toolResult(
        _ use: JSONValue, task: SupervisorTask, remaining: inout Int, proposal: inout ThreadAction?
    ) -> JSONValue {
        let name = use["name"]?.stringValue ?? ""
        let (text, isError): (String, Bool)
        if task.kind == .chat, isProposal(use) {
            (text, isError) = propose(use["input"] ?? .null, task: task, proposal: &proposal)
        } else {
            (text, isError) = SupervisorTools.execute(
                name, input: use["input"] ?? .null, files: task.files, remaining: &remaining)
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

    private static func propose(_ input: JSONValue, task: SupervisorTask, proposal: inout ThreadAction?)
        -> (String, Bool)
    {
        guard proposal == nil else { return ("refused: one session proposal per reply", true) }
        do {
            proposal = try SessionProposal.validate(input, projectPath: task.projectPath, ideas: task.ideas)
            return ("proposed: the user sees a card to start it and picks its permissions; it has not started", false)
        } catch {
            return (error.reason, true)
        }
    }

    private static func message(_ role: String, _ content: JSONValue) -> JSONValue {
        .object(["role": .string(role), "content": content])
    }

    /// The request body. The last request of a run may not call read tools: an ideas run
    /// must call `submit_ideas`, any other must answer in text.
    static func body(_ task: SupervisorTask, messages: [JSONValue], last: Bool) -> Data {
        let choice: JSONValue = switch (last, task.kind) {
        case (false, _): .object(["type": .string("auto")])
        case (true, .ideas): .object(["type": .string("tool"), "name": .string(SupervisorTools.submitIdeas)])
        case (true, _): .object(["type": .string("none")])
        }
        var fields: [String: JSONValue] = [
            "model": .string(task.kind.model),
            "max_tokens": .number(Double(task.kind.maxTokens)),
            "system": .string(task.system),
            "messages": .array(messages),
        ]
        // Without a project there is nothing to read: no tools are offered at all.
        if task.files != nil {
            fields["tools"] = .array(SupervisorTools.definitions(for: task.kind))
            fields["tool_choice"] = choice
        }
        let body: JSONValue = .object(fields)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try! encoder.encode(body)
    }
}
