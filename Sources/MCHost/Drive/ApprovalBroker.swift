import Foundation
import MCCore
import MCProtocol

/// What happens to an `ApprovalRequest` the moment it arrives.
public enum ApprovalDisposition: Equatable, Sendable {
    /// Decided now and recorded in "Decided for you" under `rule`. The answer is an allow
    /// only for a rule's allow or Codex's bypass; the one other answer is a declined form.
    case answer(ApprovalAnswer, rule: String)
    /// Pending for the user.
    case ask(DecisionDraft)
}

/// The parts of a pending `DecisionRecord` the broker decides; the engine adds ids and dates.
/// Every string is plain or bounded, and still drawn as untrusted text.
public struct DecisionDraft: Equatable, Sendable {
    public let toolName: String
    public let headline: String
    public let detail: String
    public let detailTruncated: Bool
    public let ruleReason: String
    public let question: QuestionPrompt?
    public let plan: String?
    public let form: FormPrompt?
    /// "For this session" may be offered: the agent offered it, for a tool, shown in full.
    public let offersSessionScope: Bool
    /// The user cannot see the whole request, so it can only be denied.
    public let denyOnly: Bool

    public init(
        toolName: String, headline: String, detail: String, detailTruncated: Bool, ruleReason: String,
        question: QuestionPrompt?, plan: String?, form: FormPrompt?, offersSessionScope: Bool, denyOnly: Bool
    ) {
        self.toolName = toolName
        self.headline = headline
        self.detail = detail
        self.detailTruncated = detailTruncated
        self.ruleReason = ruleReason
        self.question = question
        self.plan = plan
        self.form = form
        self.offersSessionScope = offersSessionScope
        self.denyOnly = denyOnly
    }
}

/// Approvals over the rules engine (spec §5). Pure: no store, no clock, no session.
///
/// `dispose` says whether a request is answered at once or asked; `answer` says what a
/// resolved decision sends back. Neither ever makes an allow that a rule or the user did
/// not give: whatever is unreadable, unknown or does not fit is asked, denied or left
/// unanswered (the agent waits).
public enum ApprovalBroker {
    /// The "rule" a Codex bypass session's MCP tool is allowed by.
    public static let bypassRule = "bypass-mode"
    /// The "rule" a form this app cannot show is declined by.
    public static let unsupportedFormRule = "form not supported"
    /// `ruleReason` of a request that is never the rules' to allow (Codex asking for more permissions).
    public static let escalationReason = "asks for more permissions"
    /// `ruleReason` of a request the app cannot decode or show in full.
    public static let unreadableReason = "a request the app cannot show in full"
    public static let planReason = "the plan needs your approval"
    public static let formReason = "an MCP server asks you"
    /// `DecisionRecord.toolName` of a plan and of a form.
    public static let planTool = "ExitPlanMode"
    public static let formTool = "Elicitation"
    /// Shown for a tool the agent did not name.
    public static let unnamedTool = "(unnamed tool)"
    public static let maxToolName = 128
    static let mcpPrefix = "mcp__"
    /// The modes approving a plan may switch to. Never `bypass`: that needs a presence proof
    /// and a restart, and is not this path's to give.
    static let planSwitchModes: Set<PermissionMode> = [.rules, .acceptEdits]

    // MARK: Arrival

    /// `checkout` is the session's own checkout, the root the rules judge paths against.
    public static func dispose(
        _ request: ApprovalRequest, session: SessionInfo, checkout: URL, rules: RuleEngine
    ) -> ApprovalDisposition {
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        switch request.kind {
        case .tool(let name, let input):
            return tool(name, input, request, session: session, project: project, checkout: checkout, rules: rules)
        case .question(let prompt, let raw):
            return .ask(question(request.readable ? prompt : nil, raw: raw, agent: session.agent, project: project))
        case .plan(let text, _):
            return .ask(plan(text, readable: request.readable, agent: session.agent, project: project))
        case .elicitation(let server, _, let form, _):
            // Nothing the user could fill in or read: declined, with the record as the notice.
            guard let form else { return .answer(.form(accepted: false, values: [:]), rule: unsupportedFormRule) }
            return .ask(elicitation(form, server: server, readable: request.readable, project: project))
        }
    }

    private static func tool(
        _ name: String, _ input: JSONValue, _ request: ApprovalRequest, session: SessionInfo, project: String,
        checkout: URL, rules: RuleEngine
    ) -> ApprovalDisposition {
        let shown = TextSanitizer.plain(name, maxLength: maxToolName)
        let label = shown.isEmpty ? unnamedTool : shown
        let detail = Headline.detail(toolName: label, input: input)
        // A name with hidden characters would be shown as another tool than the one that runs.
        let readable = request.readable && shown == name && !name.isEmpty
        func ask(_ reason: String) -> ApprovalDisposition {
            let denyOnly = !readable || detail.truncated
            return .ask(DecisionDraft(
                toolName: label, headline: Headline.make(toolName: label, input: input, project: project),
                detail: detail.text, detailTruncated: detail.truncated, ruleReason: reason, question: nil, plan: nil,
                form: nil, offersSessionScope: request.offersSessionScope && !denyOnly && !request.alwaysEscalate,
                denyOnly: denyOnly))
        }
        guard readable else { return ask(unreadableReason) }
        guard !request.alwaysEscalate else { return ask(escalationReason) }
        if bypassAllows(name, in: session) { return .answer(.allow(scope: .once, switchMode: nil), rule: bypassRule) }
        let cwd = request.cwd.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        switch rules.evaluate(toolName: name, toolInput: input, projectRoot: checkout, cwd: cwd) {
        case .allow(let rule): return .answer(.allow(scope: .once, switchMode: nil), rule: rule)
        case .escalate(let reason): return ask(reason)
        case .undecided: return ask(HostEngine.undecidedReason)
        }
    }

    /// Codex in bypass runs with approvals off, yet still asks for each MCP tool its config
    /// does not pre-approve: the user chose not to be asked, so the host allows it. Claude's
    /// bypass keeps asking for its protected folders on purpose; those still reach the user.
    static func bypassAllows(_ tool: String, in session: SessionInfo) -> Bool {
        session.agent == .codex && session.permissionMode == .bypass
            && tool.hasPrefix(mcpPrefix) && tool.count > mcpPrefix.count
    }

    private static func question(_ prompt: QuestionPrompt?, raw: JSONValue, agent: AgentKind, project: String) -> DecisionDraft {
        let name = agentName(agent)
        let detail = prompt.map { Headline.Detail(text: $0.plainText, truncated: false) }
            ?? Headline.detail(toolName: QuestionLimits.toolName, input: raw)
        let first = prompt?.items.first.map { ": " + $0.question } ?? " a question"
        return DecisionDraft(
            toolName: QuestionLimits.toolName,
            headline: TextSanitizer.plain(project + " · " + name + " asks" + first, maxLength: Headline.maxLength),
            detail: detail.text, detailTruncated: detail.truncated,
            ruleReason: prompt == nil ? unreadableReason : name + " asks you",
            question: prompt, plan: nil, form: nil, offersSessionScope: false, denyOnly: prompt == nil)
    }

    private static func plan(_ text: String, readable: Bool, agent: AgentKind, project: String) -> DecisionDraft {
        let shown = Headline.truncate(text, maxBytes: Headline.maxDetailBytes)
        let truncated = shown != text
        return DecisionDraft(
            toolName: planTool,
            headline: TextSanitizer.plain(
                project + " · " + agentName(agent) + " wants to start on its plan", maxLength: Headline.maxLength),
            detail: shown, detailTruncated: truncated, ruleReason: readable ? planReason : unreadableReason,
            question: nil, plan: shown, form: nil, offersSessionScope: false, denyOnly: !readable || truncated)
    }

    private static func elicitation(_ form: FormPrompt, server: String, readable: Bool, project: String) -> DecisionDraft {
        let readable = readable && FormSchema.isShownInFull(form)
        let name = TextSanitizer.plain(server, maxLength: FormSchema.maxKey)
        let who = name.isEmpty ? "An MCP server" : name
        let about = form.message.isEmpty ? "" : ": " + form.message
        return DecisionDraft(
            toolName: formTool,
            headline: TextSanitizer.plain(project + " · " + who + " asks" + about, maxLength: Headline.maxLength),
            detail: FormSchema.plainText(form), detailTruncated: false,
            ruleReason: readable ? formReason : unreadableReason,
            question: nil, plan: nil, form: readable ? form : nil, offersSessionScope: false, denyOnly: !readable)
    }

    private static func agentName(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "Claude"
        case .codex: "Codex"
        case .unknown: "The agent"
        }
    }
}

/// What a resolved decision sends back to the agent.
extension ApprovalBroker {
    /// The answer to `request` for its resolved `record`, or `nil` when nothing may be sent
    /// (the agent then waits; a turn's end or an interrupt cancels the request).
    ///
    /// `record` is the decision as resolved (for a question, carrying the user's answers);
    /// `request` is the live one from `PendingApprovals.take`. `scope`, `form` and
    /// `switchMode` are the client's wishes, each honoured only where it applies:
    /// - Nothing is sent for a pending or expired record.
    /// - A deny is always possible: a note for a tool or plan, a skip for a question, a
    ///   decline for a form.
    /// - An allow needs a record somebody allowed, of a request shown in full. A question is
    ///   allowed only with answers that fit the question the agent asked; a form only with
    ///   values that fit its fields; both, and a plan, only by the user at the laptop.
    /// - `.session` is used only when the agent offered it and the user at the laptop chose
    ///   it, and never for a request for more permissions; a mode switch only with a plan,
    ///   and never into bypass.
    public static func answer(
        for record: DecisionRecord, request: ApprovalRequest, scope: DecisionScope?, form: [String: JSONValue]?,
        switchMode: PermissionMode?
    ) -> ApprovalAnswer? {
        switch record.status {
        case .pending, .expired: return nil
        case .denied: return denial(of: request, message: record.reason)
        case .allowed: break
        }
        guard let decidedBy = record.decidedBy, request.readable, !record.detailTruncated else { return nil }
        let byUser = decidedBy == .user
        switch request.kind {
        case .tool:
            let wide = byUser && scope == .session && request.offersSessionScope && !request.alwaysEscalate
            return .allow(scope: wide ? .session : .once, switchMode: nil)
        case .question(let prompt, _):
            // An approve without answers answers nothing; the answers must fit what was asked.
            guard byUser, let prompt, let answers = record.question?.answers, let tidy = prompt.validated(answers) else { return nil }
            return .answers(tidy)
        case .plan:
            guard byUser else { return nil }
            return .allow(scope: .once, switchMode: switchMode.flatMap { planSwitchModes.contains($0) ? $0 : nil })
        case .elicitation(_, _, let prompt, _):
            guard byUser, let prompt, let values = FormSchema.validated(form, for: prompt) else { return nil }
            return .form(accepted: true, values: values)
        }
    }

    private static func denial(of request: ApprovalRequest, message: String?) -> ApprovalAnswer {
        switch request.kind {
        case .tool, .plan: .deny(message: message)
        case .question: .skipQuestion
        case .elicitation: .form(accepted: false, values: [:])
        }
    }
}
