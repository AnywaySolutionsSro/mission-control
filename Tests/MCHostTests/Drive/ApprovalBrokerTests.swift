import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A throwaway project folder and the rules engine over it, shared by the broker's suites.
struct BrokerBox {
    let base: URL
    let root: String
    let rules: RuleEngine

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("f5-broker-\(UUID().uuidString)")
        let project = base.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("let a = 1\n".utf8).write(to: project.appendingPathComponent("a.swift"))
        root = project.path
        rules = RuleEngine(home: base.appendingPathComponent("home").path)
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    func session(agent: AgentKind = .claude, mode: PermissionMode = .rules) -> SessionInfo {
        SessionInfo(
            id: "s1", name: "one", projectPath: root, status: .working,
            lastActivity: Date(timeIntervalSince1970: 1_800_000_000), task: nil, agent: agent, permissionMode: mode)
    }

    func dispose(
        _ kind: ApprovalRequest.Kind, agent: AgentKind = .claude, mode: PermissionMode = .rules, cwd: String? = nil,
        offersSessionScope: Bool = false, alwaysEscalate: Bool = false, readable: Bool = true
    ) -> ApprovalDisposition {
        let request = ApprovalRequest(
            id: AgentRequestID(raw: "f1"), kind: kind, toolUseId: "toolu_1", cwd: cwd,
            offersSessionScope: offersSessionScope, alwaysEscalate: alwaysEscalate, readable: readable)
        return ApprovalBroker.dispose(
            request, session: session(agent: agent, mode: mode), checkout: URL(fileURLWithPath: root), rules: rules)
    }

    /// The draft of a request that must be asked; records an issue when it was answered.
    func asked(
        _ kind: ApprovalRequest.Kind, agent: AgentKind = .claude, mode: PermissionMode = .rules, cwd: String? = nil,
        offersSessionScope: Bool = false, alwaysEscalate: Bool = false, readable: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> DecisionDraft? {
        let disposition = dispose(
            kind, agent: agent, mode: mode, cwd: cwd, offersSessionScope: offersSessionScope,
            alwaysEscalate: alwaysEscalate, readable: readable)
        guard case .ask(let draft) = disposition else {
            Issue.record("must ask, got \(disposition)", sourceLocation: sourceLocation)
            return nil
        }
        return draft
    }
}

func bash(_ command: String) -> ApprovalRequest.Kind {
    .tool(name: "Bash", input: .object(["command": .string(command)]))
}

let colourInput = FormSchemaTests.json(
    #"{"questions":[{"question":"Which colour?","header":"Colour","options":[{"label":"Red"},{"label":"Blue"}]}]}"#)
let colourPrompt = QuestionPrompt.parse(toolInput: colourInput)!
let once = ApprovalAnswer.allow(scope: .once, switchMode: nil)

/// F5: what happens to a request the moment it arrives. Only a rule's allow (or Codex's
/// bypass for an MCP tool) answers; everything else is the user's.
struct ApprovalBrokerTests {
    let box: BrokerBox

    init() throws { box = try BrokerBox() }

    // MARK: Tools and the rules

    @Test func anEscalatedCommandIsAskedEvenInAcceptEdits() {
        defer { box.remove() }
        for mode in PermissionMode.allCases {
            for agent in [AgentKind.claude, .codex, .unknown] {
                let draft = box.asked(bash("git push --force"), agent: agent, mode: mode)
                #expect(draft?.ruleReason == "git push")
                #expect(draft?.denyOnly == false)
                #expect(draft?.toolName == "Bash")
                #expect(draft?.headline == "proj · Bash: git push --force")
                #expect(draft?.detail == "git push --force")
                #expect(draft?.detailTruncated == false)
                #expect(draft?.question == nil && draft?.plan == nil && draft?.form == nil)
            }
        }
    }

    /// The brief names this rule "read inside project"; the rules engine's own name for it is
    /// `read-only-tool`, and the broker passes the engine's name through unchanged.
    @Test func aRuleAllowAnswersAtOnce() {
        defer { box.remove() }
        #expect(box.dispose(.tool(name: "Read", input: .object(["file_path": .string("\(box.root)/a.swift")])), mode: .rules)
            == .answer(once, rule: "read-only-tool"))
        #expect(box.dispose(.tool(name: "Edit", input: .object(["file_path": .string("\(box.root)/a.swift")])))
            == .answer(once, rule: "edit-in-project"))
    }

    @Test func aRuleAllowNeverCarriesSessionScopeOrAMode() {
        defer { box.remove() }
        let input = JSONValue.object(["file_path": .string("\(box.root)/a.swift")])
        #expect(box.dispose(.tool(name: "Read", input: input), offersSessionScope: true) == .answer(once, rule: "read-only-tool"))
    }

    @Test func whatNoRuleCoversIsAsked() {
        defer { box.remove() }
        let draft = box.asked(bash("make deploy"), offersSessionScope: true)
        #expect(draft?.ruleReason == HostEngine.undecidedReason)
        #expect(draft?.offersSessionScope == true)
        #expect(draft?.denyOnly == false)
        #expect(box.asked(bash("make deploy"))?.offersSessionScope == false)
        // Codex's command tool is not one the rules know: asked, in every mode but bypass's MCP case.
        #expect(box.asked(.tool(name: "shell", input: .object(["command": .string("ls")])), agent: .codex)?.ruleReason
            == HostEngine.undecidedReason)
    }

    @Test func theWorkingDirectoryReachesTheRules() throws {
        defer { box.remove() }
        try FileManager.default.createDirectory(atPath: box.root + "/.git", withIntermediateDirectories: true)
        // `git status` is read-only only at the repository root.
        #expect(box.dispose(bash("git status"), cwd: box.root) == .answer(once, rule: "git status"))
        #expect(box.asked(bash("git status"), cwd: nil) != nil)
        #expect(box.asked(bash("git status"), cwd: "proj") != nil)
        #expect(box.asked(bash("git status"), cwd: box.base.path) != nil)
    }

    @Test func aDetailTooLongToShowIsDenyOnly() {
        defer { box.remove() }
        let long = "echo " + String(repeating: "a", count: Headline.maxDetailBytes)
        let draft = box.asked(bash(long), offersSessionScope: true)
        #expect(draft?.detailTruncated == true)
        #expect(draft?.denyOnly == true)
        #expect(draft?.offersSessionScope == false)
    }

    // MARK: Bypass

    @Test func codexBypassAllowsMcpToolsButNotPermissionEscalations() {
        defer { box.remove() }
        #expect(box.dispose(.tool(name: "mcp__node_repl__js", input: .object([:])), agent: .codex, mode: .bypass)
            == .answer(once, rule: "bypass-mode"))
        #expect(ApprovalBroker.bypassRule == "bypass-mode")
        let draft = box.asked(.tool(name: "permissions", input: .object([:])), agent: .codex, mode: .bypass, alwaysEscalate: true)
        #expect(draft?.ruleReason == ApprovalBroker.escalationReason)
        // Not even an MCP name, a rule's allow or a session offer gets past "always escalate".
        #expect(box.asked(.tool(name: "mcp__a__b", input: .object([:])), agent: .codex, mode: .bypass, alwaysEscalate: true) != nil)
        let read = ApprovalRequest.Kind.tool(name: "Read", input: .object(["file_path": .string("\(box.root)/a.swift")]))
        let escalated = box.asked(read, offersSessionScope: true, alwaysEscalate: true)
        #expect(escalated?.ruleReason == ApprovalBroker.escalationReason)
        #expect(escalated?.offersSessionScope == false)
    }

    @Test func codexBypassIsOnlyForMcpToolsOfACodexBypassSession() {
        defer { box.remove() }
        let mcp = ApprovalRequest.Kind.tool(name: "mcp__node_repl__js", input: .object([:]))
        for mode in PermissionMode.allCases where mode != .bypass {
            #expect(box.asked(mcp, agent: .codex, mode: mode)?.ruleReason == HostEngine.undecidedReason)
        }
        #expect(box.asked(mcp, agent: .unknown, mode: .bypass) != nil)
        // Anything else Codex asks in bypass goes through the rules like everywhere.
        #expect(box.asked(bash("git push"), agent: .codex, mode: .bypass)?.ruleReason == "git push")
        #expect(box.asked(.tool(name: "shell", input: .object([:])), agent: .codex, mode: .bypass) != nil)
        #expect(box.asked(.tool(name: "mcp__", input: .object([:])), agent: .codex, mode: .bypass) != nil)
        #expect(box.asked(.tool(name: "xmcp__a__b", input: .object([:])), agent: .codex, mode: .bypass) != nil)
    }

    @Test func claudeBypassStillAsksWhatClaudeAsks() {
        defer { box.remove() }
        let protectedPath = JSONValue.object(["file_path": .string("\(box.root)/.git/config"), "content": .string("x")])
        #expect(box.asked(.tool(name: "Write", input: protectedPath), agent: .claude, mode: .bypass)?.ruleReason == "edit to control file")
        #expect(box.asked(.tool(name: "mcp__node_repl__js", input: .object([:])), agent: .claude, mode: .bypass) != nil)
    }

    // MARK: Questions, plans, forms

    @Test func questionsAndPlansAreNeverTheRules() {
        defer { box.remove() }
        for mode in PermissionMode.allCases {
            for agent in [AgentKind.claude, .codex] {
                let question = box.asked(.question(colourPrompt, raw: colourInput), agent: agent, mode: mode, offersSessionScope: true)
                #expect(question?.question == colourPrompt)
                #expect(question?.toolName == QuestionLimits.toolName)
                #expect(question?.denyOnly == false)
                #expect(question?.offersSessionScope == false)
                #expect(question?.detail == colourPrompt.plainText)
                #expect(question?.plan == nil && question?.form == nil)

                let plan = box.asked(.plan(text: "1. Do **it**", raw: .object(["plan": .string("1. Do **it**")])), agent: agent, mode: mode)
                #expect(plan?.plan == "1. Do **it**")
                #expect(plan?.detail == "1. Do **it**")
                #expect(plan?.toolName == ApprovalBroker.planTool)
                #expect(plan?.ruleReason == ApprovalBroker.planReason)
                #expect(plan?.denyOnly == false)
                #expect(plan?.offersSessionScope == false)
                #expect(plan?.question == nil)
            }
        }
        #expect(box.asked(.question(colourPrompt, raw: colourInput))?.headline == "proj · Claude asks: Which colour?")
        #expect(box.asked(.question(colourPrompt, raw: colourInput))?.ruleReason == "Claude asks you")
        #expect(box.asked(.question(colourPrompt, raw: colourInput), agent: .codex)?.headline == "proj · Codex asks: Which colour?")
        #expect(box.asked(.question(colourPrompt, raw: colourInput), agent: .unknown)?.ruleReason == "The agent asks you")
        #expect(box.asked(.plan(text: "p", raw: .null))?.headline == "proj · Claude wants to start on its plan")
    }

    @Test func aQuestionTheAppCannotReadIsDenyOnly() {
        defer { box.remove() }
        let raw = JSONValue.object(["questions": .string("?")])
        let draft = box.asked(.question(nil, raw: raw))
        #expect(draft?.denyOnly == true)
        #expect(draft?.question == nil)
        #expect(draft?.ruleReason == ApprovalBroker.unreadableReason)
        #expect(draft?.headline == "proj · Claude asks a question")
        #expect(draft?.detail == #"{"questions":"?"}"#)
        // Marked unreadable by the driver, its questions are not offered for an answer either.
        let marked = box.asked(.question(colourPrompt, raw: colourInput), readable: false)
        #expect(marked?.denyOnly == true)
        #expect(marked?.question == nil)
    }

    @Test func aPlanTooLongToShowIsDenyOnly() {
        defer { box.remove() }
        let draft = box.asked(.plan(text: String(repeating: "p", count: Headline.maxDetailBytes + 1), raw: .null))
        #expect(draft?.denyOnly == true)
        #expect(draft?.detailTruncated == true)
        #expect(draft?.plan?.utf8.count == Headline.maxDetailBytes)
    }

    @Test func aFormIsAskedAndOneThatCannotBeShownIsDeclined() {
        defer { box.remove() }
        let form = FormSchemaTests.prompt
        for (agent, mode) in [(AgentKind.claude, PermissionMode.rules), (.codex, .bypass), (.claude, .bypass)] {
            let draft = box.asked(
                .elicitation(server: "zoo\u{1B}[31m", message: "Who?", form: form, url: nil), agent: agent, mode: mode,
                offersSessionScope: true)
            #expect(draft?.form == form)
            #expect(draft?.toolName == ApprovalBroker.formTool)
            #expect(draft?.headline == "proj · zoo asks: Who?")
            #expect(draft?.ruleReason == ApprovalBroker.formReason)
            #expect(draft?.detail == FormSchema.plainText(form))
            #expect(draft?.denyOnly == false)
            #expect(draft?.offersSessionScope == false)
            // Not a flat form: declined at once, never accepted.
            #expect(box.dispose(.elicitation(server: "zoo", message: "Who?", form: nil, url: nil), agent: agent, mode: mode)
                == .answer(.form(accepted: false, values: [:]), rule: ApprovalBroker.unsupportedFormRule))
        }
        let unreadable = box.asked(.elicitation(server: "zoo", message: "Who?", form: form, url: nil), readable: false)
        #expect(unreadable?.denyOnly == true)
        #expect(unreadable?.form == nil)
        // A field of a kind this version cannot show: the form can only be declined.
        let odd = FormPrompt(message: "m", fields: [FormField(key: "a", label: "a", kind: .unknown, required: false)], url: nil)
        let unshown = box.asked(.elicitation(server: "zoo", message: "m", form: odd, url: nil))
        #expect(unshown?.denyOnly == true)
        #expect(unshown?.form == nil)
        #expect(unshown?.ruleReason == ApprovalBroker.unreadableReason)
        let bare = FormPrompt(message: "", fields: [], url: nil)
        #expect(box.asked(.elicitation(server: " ", message: "", form: bare, url: nil))?.headline == "proj · An MCP server asks")
    }

    // MARK: Requests that cannot be shown

    @Test func anUnreadableRequestIsDenyOnly() {
        defer { box.remove() }
        // Even one the rules would allow, in a Codex bypass session, offered for the session.
        let read = ApprovalRequest.Kind.tool(name: "Read", input: .object(["file_path": .string("\(box.root)/a.swift")]))
        let kinds: [ApprovalRequest.Kind] = [
            read, .tool(name: "mcp__a__b", input: .null), bash("ls"), .plan(text: "p", raw: .null),
            .question(colourPrompt, raw: colourInput),
        ]
        for kind in kinds {
            let draft = box.asked(kind, agent: .codex, mode: .bypass, offersSessionScope: true, readable: false)
            #expect(draft?.denyOnly == true)
            #expect(draft?.offersSessionScope == false)
            #expect(draft?.ruleReason == ApprovalBroker.unreadableReason)
        }
    }

    @Test func aToolNameThatIsNotPlainIsDenyOnly() {
        defer { box.remove() }
        for name in ["", "Read\u{200B}", "Ba\u{1B}[31msh", " Bash", "mcp__a__b\n", String(repeating: "n", count: ApprovalBroker.maxToolName + 1)] {
            let draft = box.asked(
                .tool(name: name, input: .object(["file_path": .string("\(box.root)/a.swift")])), agent: .codex, mode: .bypass)
            #expect(draft?.denyOnly == true, "\(name.debugDescription)")
            #expect(draft?.ruleReason == ApprovalBroker.unreadableReason)
            #expect((draft?.toolName.count ?? 0) <= ApprovalBroker.maxToolName)
            #expect(draft?.toolName.isEmpty == false)
        }
        #expect(box.asked(.tool(name: "", input: .null))?.toolName == ApprovalBroker.unnamedTool)
    }
}

/// F5: what is sent to the agent once a decision is resolved. An allow needs a resolved,
/// readable record that a rule, the user or the phone allowed; everything else sends less.
struct ApprovalAnswerTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func record(
        _ status: DecisionStatus = .allowed, by: DecidedBy? = .user, reason: String? = nil, truncated: Bool = false,
        question: QuestionPrompt? = nil
    ) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: "s1", requestId: "f1", toolName: "Bash", headline: "h", detail: "d", status: status,
            decidedBy: by, reason: reason, createdAt: date, decidedAt: date, ruleReason: nil, detailTruncated: truncated,
            question: question)
    }

    static func request(
        _ kind: ApprovalRequest.Kind = bash("make deploy"), offers: Bool = false, escalate: Bool = false, readable: Bool = true
    ) -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: "f1"), kind: kind, toolUseId: nil, cwd: nil, offersSessionScope: offers,
            alwaysEscalate: escalate, readable: readable)
    }

    static func answer(
        _ record: DecisionRecord, request: ApprovalRequest = request(), scope: DecisionScope? = nil,
        form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil
    ) -> ApprovalAnswer? {
        ApprovalBroker.answer(for: record, request: request, scope: scope, form: form, switchMode: switchMode)
    }

    static let question = request(.question(colourPrompt, raw: colourInput))
    static let plan = request(.plan(text: "p", raw: .null))
    static let form = request(.elicitation(server: "zoo", message: "Who?", form: FormSchemaTests.prompt, url: nil))
    static let everyKind = [request(), question, plan, form]

    // MARK: Nothing unresolved is answered

    @Test func aPendingOrExpiredDecisionAnswersNothing() {
        for request in Self.everyKind {
            for status in [DecisionStatus.pending, .expired] {
                #expect(Self.answer(Self.record(status), request: request, scope: .session, form: ["name": .string("a")]) == nil)
                #expect(Self.answer(Self.record(status, by: nil), request: request) == nil)
            }
        }
    }

    @Test func anAllowNobodyGaveAnswersNothing() {
        for request in Self.everyKind {
            #expect(Self.answer(Self.record(.allowed, by: nil), request: request, form: ["name": .string("a")]) == nil)
        }
    }

    @Test func anAllowOfWhatCouldNotBeShownAnswersNothing() {
        let answered = Self.record(question: colourPrompt.answered([QuestionAnswer(selected: [0])]))
        for by in [DecidedBy.user, .phone, .rule("read-only-tool")] {
            for request in Self.everyKind {
                let unreadable = Self.request(request.kind, offers: true, readable: false)
                #expect(Self.answer(Self.record(by: by), request: unreadable, form: ["name": .string("a")]) == nil)
                #expect(Self.answer(Self.record(by: by, truncated: true), request: request, form: ["name": .string("a")]) == nil)
            }
            #expect(Self.answer(answered, request: Self.request(Self.question.kind, readable: false)) == nil)
        }
    }

    // MARK: Tools

    @Test func anAllowIsOnceForARuleTheUserAndThePhone() {
        for by in [DecidedBy.user, .phone, .rule("read-only-tool")] {
            #expect(Self.answer(Self.record(by: by)) == once)
        }
    }

    @Test func sessionScopeIsOnlyUsedWhenOffered() {
        let allowed = Self.record()
        #expect(Self.answer(allowed, request: Self.request(offers: false), scope: .session) == once)
        #expect(Self.answer(allowed, request: Self.request(offers: true), scope: .session) == .allow(scope: .session, switchMode: nil))
        #expect(Self.answer(allowed, request: Self.request(offers: true), scope: .once) == once)
        #expect(Self.answer(allowed, request: Self.request(offers: true), scope: nil) == once)
    }

    @Test func sessionScopeIsTheUsersAtTheLaptopOnly() {
        let offering = Self.request(offers: true)
        #expect(Self.answer(Self.record(by: .phone), request: offering, scope: .session) == once)
        #expect(Self.answer(Self.record(by: .rule("r")), request: offering, scope: .session) == once)
        // A request for more permissions is granted once, whatever it offers.
        #expect(Self.answer(Self.record(), request: Self.request(offers: true, escalate: true), scope: .session) == once)
    }

    @Test func aToolAllowNeverSwitchesTheModeOrCarriesAForm() {
        for mode in PermissionMode.allCases {
            #expect(Self.answer(Self.record(), switchMode: mode) == once)
        }
        #expect(Self.answer(Self.record(), form: ["a": .bool(true)]) == once)
    }

    @Test func aDenyCarriesTheUsersNote() {
        #expect(Self.answer(Self.record(.denied, reason: "not now")) == .deny(message: "not now"))
        #expect(Self.answer(Self.record(.denied), scope: .session, switchMode: .bypass) == .deny(message: nil))
        #expect(Self.answer(Self.record(.denied, by: nil)) == .deny(message: nil))
        // A deny is always possible: for what could not be shown too.
        #expect(Self.answer(Self.record(.denied, truncated: true), request: Self.request(readable: false)) == .deny(message: nil))
        #expect(Self.answer(Self.record(.denied, reason: "no"), request: Self.plan) == .deny(message: "no"))
    }

    // MARK: Questions

    @Test func approvingAQuestionAnswersNothing() {
        let allowedQuestionWithoutAnswers = Self.record(question: colourPrompt)
        #expect(ApprovalBroker.answer(for: allowedQuestionWithoutAnswers, request: Self.question, scope: nil, form: nil, switchMode: nil) == nil)
        #expect(Self.answer(Self.record(), request: Self.question, scope: .session, switchMode: .acceptEdits) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: Self.question) == nil)
    }

    @Test func anAnsweredQuestionSendsItsAnswers() {
        let answered = Self.record(question: colourPrompt.answered([QuestionAnswer(selected: [1], other: nil)]))
        #expect(Self.answer(answered, request: Self.question) == .answers([QuestionAnswer(selected: [1])]))
    }

    @Test func answersMustFitTheQuestionTheAgentAsked() {
        // An option that does not exist, and two answers to one question.
        let wrong = Self.record(question: colourPrompt.answered([QuestionAnswer(selected: [7])]))
        #expect(Self.answer(wrong, request: Self.question) == nil)
        let two = Self.record(question: colourPrompt.answered([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [1])]))
        #expect(Self.answer(two, request: Self.question) == nil)
        // The record's own question does not count: only the live request's does.
        let other = QuestionPrompt(items: [QuestionItem(question: "Sure?", header: "", options: [], multiSelect: false)])
        let typed = Self.record(question: other.answered([QuestionAnswer(selected: [], other: "yes")]))
        #expect(Self.answer(typed, request: Self.request(.question(other, raw: .null))) == .answers([QuestionAnswer(selected: [], other: "yes")]))
        #expect(Self.answer(typed, request: Self.question) == .answers([QuestionAnswer(selected: [], other: "yes")]))
        let picked = Self.record(question: colourPrompt.answered([QuestionAnswer(selected: [1])]))
        #expect(Self.answer(picked, request: Self.request(.question(other, raw: .null))) == nil)
        // A question the app could not read has nothing to answer.
        #expect(Self.answer(picked, request: Self.request(.question(nil, raw: colourInput))) == nil)
    }

    @Test func aDeniedQuestionIsSkipped() {
        #expect(Self.answer(Self.record(.denied, reason: QuestionLimits.skippedReason), request: Self.question) == .skipQuestion)
        #expect(Self.answer(Self.record(.denied, reason: "no"), request: Self.request(.question(nil, raw: .null), readable: false)) == .skipQuestion)
    }

    // MARK: Plans

    @Test func approvingAPlanMaySwitchToAModeThatAsksMore() {
        #expect(Self.answer(Self.record(), request: Self.plan) == once)
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .acceptEdits) == .allow(scope: .once, switchMode: .acceptEdits))
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .rules) == .allow(scope: .once, switchMode: .rules))
        // Never into bypass (that needs a presence proof and a restart), nor back into plan:
        // the plan is approved as the user said, and the mode stays.
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .bypass) == once)
        #expect(Self.answer(Self.record(), request: Self.plan, switchMode: .plan) == once)
    }

    @Test func aPlanIsApprovedOnceAndOnlyByTheUserAtTheLaptop() {
        let offering = Self.request(Self.plan.kind, offers: true)
        #expect(Self.answer(Self.record(), request: offering, scope: .session, switchMode: .acceptEdits)
            == .allow(scope: .once, switchMode: .acceptEdits))
        #expect(Self.answer(Self.record(by: .phone), request: Self.plan) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: Self.plan) == nil)
    }

    // MARK: Forms

    @Test func anAcceptedFormSendsValuesThatFit() {
        let values: [String: JSONValue] = ["name": .string("Ann"), "ok": .bool(true)]
        #expect(Self.answer(Self.record(), request: Self.form, form: values) == .form(accepted: true, values: values))
        #expect(Self.answer(Self.record(), request: Self.form, scope: .session, form: values, switchMode: .bypass)
            == .form(accepted: true, values: values))
    }

    @Test func aFormThatDoesNotFitOrNobodyFilledInAnswersNothing() {
        #expect(Self.answer(Self.record(), request: Self.form, form: nil) == nil)
        #expect(Self.answer(Self.record(), request: Self.form, form: ["name": .number(1)]) == nil)
        #expect(Self.answer(Self.record(), request: Self.form, form: ["name": .string("a"), "x": .null]) == nil)
        #expect(Self.answer(Self.record(by: .phone), request: Self.form, form: ["name": .string("a")]) == nil)
        #expect(Self.answer(Self.record(by: .rule("r")), request: Self.form, form: ["name": .string("a")]) == nil)
        let odd = FormPrompt(message: "m", fields: [FormField(key: "a", label: "a", kind: .unknown, required: false)], url: nil)
        #expect(Self.answer(Self.record(), request: Self.request(.elicitation(server: "z", message: "m", form: odd, url: nil)), form: [:]) == nil)
        let shapeless = Self.request(.elicitation(server: "zoo", message: "m", form: nil, url: nil))
        #expect(Self.answer(Self.record(), request: shapeless, form: [:]) == nil)
    }

    @Test func aDeniedFormIsDeclined() {
        let declined = ApprovalAnswer.form(accepted: false, values: [:])
        #expect(Self.answer(Self.record(.denied, reason: "no"), request: Self.form, form: ["name": .string("a")]) == declined)
        #expect(Self.answer(Self.record(.denied, by: .rule(ApprovalBroker.unsupportedFormRule)),
                            request: Self.request(.elicitation(server: "zoo", message: "m", form: nil, url: nil))) == declined)
    }

    @Test func aPageOnlyFormIsAcceptedEmpty() {
        let page = Self.request(.elicitation(
            server: "zoo", message: "Sign in", form: FormPrompt(message: "Sign in", fields: [], url: "https://example.com"),
            url: "https://example.com"))
        #expect(Self.answer(Self.record(), request: page) == .form(accepted: true, values: [:]))
    }
}
