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
    /// What the request asks beyond its detail (`DecisionRecord.notes`).
    public let notes: [String]
    /// "For this session" may be offered: the agent offered it, for a tool, shown in full.
    public let offersSessionScope: Bool
    /// The user cannot see the whole request, so it can only be denied.
    public let denyOnly: Bool

    public init(
        toolName: String, headline: String, detail: String, detailTruncated: Bool, ruleReason: String,
        question: QuestionPrompt?, plan: String?, form: FormPrompt?, notes: [String] = [], offersSessionScope: Bool,
        denyOnly: Bool
    ) {
        self.notes = notes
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

/// Approvals over the rules engine (spec §5). No store, no clock, no session, and nothing is
/// written. It does read the file system: the rules engine and the card of an edit tool
/// resolve paths and links (`RuleEngine`, `Headline.editTarget`), so the same request can
/// read differently once a link on its path changes.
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
    /// `ruleReason` of a command that asks to run outside the sandbox: never a rule's to allow.
    public static let sandboxReason = "asks to run outside the sandbox"
    /// `ruleReason` of a request the app cannot decode or show in full.
    public static let unreadableReason = "a request the app cannot show in full"
    public static let planReason = "the plan needs your approval"
    public static let formReason = "an MCP server asks you"
    /// `DecisionRecord.toolName` of a plan and of a form.
    public static let planTool = "ExitPlanMode"
    public static let formTool = "Elicitation"
    /// The first line of a form's detail, before the MCP server's name.
    public static let formSource = "From: "
    /// Shown for a tool the agent did not name.
    public static let unnamedTool = "(unnamed tool)"
    public static let maxToolName = 128
    static let mcpPrefix = "mcp__"
    /// The modes approving a plan may switch to. Never `bypass`: that needs a presence proof
    /// and a restart, and is not this path's to give.
    static let planSwitchModes: Set<PermissionMode> = [.rules, .acceptEdits]

    // MARK: What the user is shown

    /// The parts of a request's card that depend on the request alone, and whether it can be
    /// read in full. `dispose` builds the pending decision from this and `answer` computes it
    /// again from the live request, so an allow is held to exactly what `dispose` declared:
    /// nothing stored in between is trusted for it.
    struct Shown: Equatable {
        let toolName: String
        let detail: String
        let detailTruncated: Bool
        /// The user cannot see the whole request, so it can only be denied.
        let denyOnly: Bool
        /// What the request asks beyond its detail (`Headline.Detail.notes`).
        var notes: [String] = []
    }

    static func shown(_ request: ApprovalRequest) -> Shown {
        switch request.kind {
        case .tool(let name, let input):
            let plain = TextSanitizer.plain(name, maxLength: maxToolName)
            let label = plain.isEmpty ? unnamedTool : plain
            let detail = Headline.detail(toolName: label, input: input)
            // A name with hidden characters would be shown as another tool than the one that runs.
            let named = plain == name && !name.isEmpty
            return Shown(
                toolName: label, detail: detail.text, detailTruncated: detail.truncated,
                denyOnly: !request.readable || !named || detail.truncated
                    || !Headline.showsWholeInput(toolName: name, input: input),
                notes: detail.notes)
        case .question(let prompt, let raw):
            guard request.readable, let prompt else {
                let detail = Headline.detail(toolName: QuestionLimits.toolName, input: raw)
                return Shown(
                    toolName: QuestionLimits.toolName, detail: detail.text, detailTruncated: detail.truncated, denyOnly: true)
            }
            return Shown(toolName: QuestionLimits.toolName, detail: prompt.plainText, detailTruncated: false, denyOnly: false)
        case .plan(let text, _):
            let cut = Headline.truncate(text, maxBytes: Headline.maxDetailBytes)
            return Shown(
                toolName: planTool, detail: cut, detailTruncated: cut != text, denyOnly: !request.readable || cut != text)
        case .elicitation(let server, let message, let form, let url):
            // The server's name is part of what the user reads and of the record an answer
            // must match. One that cleaning changed, or that is cut, could read as another's.
            let name = TextSanitizer.plain(String(server.prefix(4 * FormSchema.maxKey)), maxLength: FormSchema.maxKey)
            let from = formSource + name
            guard let form else { return Shown(toolName: formTool, detail: from, detailTruncated: false, denyOnly: true) }
            let whole = request.readable && !server.isEmpty && name == server
                && FormSchema.isShownInFull(form) && FormSchema.carries(form, message: message, url: url)
            return Shown(
                toolName: formTool, detail: from + "\n" + FormSchema.plainText(form), detailTruncated: false, denyOnly: !whole)
        }
    }

    // MARK: Arrival

    /// `checkout` is the session's own checkout, the root the rules judge paths against.
    public static func dispose(
        _ request: ApprovalRequest, session: SessionInfo, checkout: URL, rules: RuleEngine
    ) -> ApprovalDisposition {
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        let shown = shown(request)
        func ask(_ reason: String, headline: String, sessionScope: Bool = false) -> ApprovalDisposition {
            let question: QuestionPrompt? = if case .question(let prompt, _) = request.kind, !shown.denyOnly { prompt } else { nil }
            let plan: String? = if case .plan = request.kind { shown.detail } else { nil }
            let form: FormPrompt? = if case .elicitation(_, _, let form, _) = request.kind, !shown.denyOnly { form } else { nil }
            return .ask(DecisionDraft(
                toolName: shown.toolName, headline: TextSanitizer.plain(headline, maxLength: Headline.maxLength),
                detail: shown.detail, detailTruncated: shown.detailTruncated,
                ruleReason: shown.denyOnly ? unreadableReason : reason, question: question, plan: plan, form: form,
                notes: shown.notes,
                offersSessionScope: sessionScope && !shown.denyOnly, denyOnly: shown.denyOnly))
        }
        let agent = agentName(session.agent)
        switch request.kind {
        case .tool(let name, let input):
            let headline = Headline.make(toolName: shown.toolName, input: input, project: project)
            guard !shown.denyOnly else { return ask(unreadableReason, headline: headline) }
            // The sandbox first: a driver marks such a call always-escalate too, and the card
            // should say which of the two it is.
            guard !Headline.disablesSandbox(toolName: name, input: input) else { return ask(sandboxReason, headline: headline) }
            guard !request.alwaysEscalate else { return ask(escalationReason, headline: headline) }
            if bypassAllows(name, in: session) { return .answer(.allow(scope: .once, switchMode: nil), rule: bypassRule) }
            let cwd = request.cwd.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            switch rules.evaluate(toolName: name, toolInput: input, projectRoot: checkout, cwd: cwd) {
            case .allow(let rule): return .answer(.allow(scope: .once, switchMode: nil), rule: rule)
            case .escalate(let reason): return ask(reason, headline: headline, sessionScope: request.offersSessionScope)
            case .undecided:
                return ask(HostEngine.undecidedReason, headline: headline, sessionScope: request.offersSessionScope)
            }
        case .question(let prompt, _):
            let first = shown.denyOnly ? nil : prompt?.items.first?.question
            return ask(agent + " asks you", headline: project + " · " + agent + " asks" + (first.map { ": " + $0 } ?? " a question"))
        case .plan:
            return ask(planReason, headline: project + " · " + agent + " wants to start on its plan")
        case .elicitation(let server, _, let form, _):
            // Nothing the user could fill in or read: declined, with the record as the notice.
            guard let form else { return .answer(.form(accepted: false, values: [:]), rule: unsupportedFormRule) }
            let name = TextSanitizer.plain(server, maxLength: FormSchema.maxKey)
            let about = form.message.isEmpty ? "" : ": " + form.message
            return ask(formReason, headline: project + " · " + (name.isEmpty ? "An MCP server" : name) + " asks" + about)
        }
    }

    /// Codex in bypass runs with approvals off, yet still asks for each MCP tool its config
    /// does not pre-approve: the user chose not to be asked, so the host allows it. Claude's
    /// bypass keeps asking for its protected folders on purpose; those still reach the user.
    static func bypassAllows(_ tool: String, in session: SessionInfo) -> Bool {
        session.agent == .codex && session.permissionMode == .bypass
            && tool.hasPrefix(mcpPrefix) && tool.count > mcpPrefix.count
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
    /// - An allow is the user's or the phone's, never a rule's here: a rule's allow is the
    ///   answer `dispose` gave, and is sent as that.
    /// - An allow needs a request that can be shown in full, judged again from the live
    ///   request exactly as `dispose` judged it (the record's own flags are not trusted), and
    ///   a record that is of this request: the same tool name, detail and notes the user was
    ///   shown.
    /// - A question is allowed only with answers that fit the question the agent asked; a
    ///   form only with values that fit its fields. Both, a plan and a request for more
    ///   permissions are allowed only by the user at the laptop.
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
        let shown = shown(request)
        guard !shown.denyOnly, shown.toolName == record.toolName, shown.detail == record.detail,
              shown.notes == record.notes
        else { return nil }
        let byUser = record.decidedBy == .user
        guard byUser || (record.decidedBy == .phone && !request.alwaysEscalate) else { return nil }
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
