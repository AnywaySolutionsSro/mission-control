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
            offersSessionScope: offersSessionScope, alwaysEscalate: alwaysEscalate, readable: readable,
            sessionRule: offersSessionScope ? "Bash(make deploy)" : nil)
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

/// Requests and values the broker's suites share.
enum BrokerFixtures {
    static func bash(_ command: String) -> ApprovalRequest.Kind {
        .tool(name: "Bash", input: .object(["command": .string(command)]))
    }

    static let colourInput = FormSchemaTests.json(
        #"{"questions":[{"question":"Which colour?","header":"Colour","options":[{"label":"Red"},{"label":"Blue"}]}]}"#)
    static let colourPrompt = QuestionPrompt.parse(toolInput: colourInput)!
    static let once = ApprovalAnswer.allow(scope: .once, switchMode: nil)
}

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
                let draft = box.asked(BrokerFixtures.bash("git push --force"), agent: agent, mode: mode)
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

    // MARK: What a Bash call asks beyond its command

    private func bash(_ more: [String: JSONValue], command: String = "git status") -> ApprovalRequest.Kind {
        .tool(name: "Bash", input: .object(["command": .string(command)].merging(more) { _, new in new }))
    }

    @Test func whatChangesHowACommandRunsIsInTheNotesNotInTheCommand() {
        defer { box.remove() }
        let push = "git push --force"
        func notes(_ more: [String: JSONValue]) -> [String]? {
            let draft = box.asked(bash(more, command: push))
            #expect(draft?.detail == push)
            return draft?.notes
        }
        #expect(notes([:]) == [])
        #expect(notes(["run_in_background": true]) == ["in background"])
        #expect(notes(["timeout": 600_000]) == ["timeout 600 s"])
        #expect(notes(["dangerouslyDisableSandbox": true]) == ["sandbox disabled"])
        #expect(notes(["run_in_background": true, "timeout": 600_000, "dangerouslyDisableSandbox": true, "description": "Push"])
            == ["in background", "timeout 600 s", "sandbox disabled"])
        #expect(notes(["timeout": 5_000, "dangerouslyDisableSandbox": true]) == ["timeout 5 s", "sandbox disabled"])
        // The defaults say nothing.
        #expect(notes(["run_in_background": false, "dangerouslyDisableSandbox": false, "timeout": .null]) == [])
        for (timeout, shown) in [(JSONValue.number(0), "0 s"), (1_500, "1500 ms"), (1_500.5, "1500.5 ms"), (-2_000, "-2 s"), (1e300, "1e+300 ms")] {
            #expect(notes(["timeout": timeout]) == ["timeout " + shown])
        }
        #expect(box.asked(bash(["timeout": 600_000], command: push))?.denyOnly == false)
    }

    @Test func aMemberOfTheWrongKindIsNamedAndTheRequestIsDenyOnly() {
        defer { box.remove() }
        let odd = box.asked(bash(["run_in_background": "yes", "timeout": "soon", "dangerouslyDisableSandbox": 1]))
        #expect(odd?.notes == ["run_in_background: unreadable", "timeout: unreadable", "dangerouslyDisableSandbox: unreadable"])
        #expect(odd?.denyOnly == true)
        // What the agent wrote there is never shown as a note: a note is Octopod's words.
        let hostile = box.asked(bash(["run_in_background": .string(String(repeating: "x\u{202E}", count: 50_000))]))
        #expect(hostile?.notes == ["run_in_background: unreadable"])
        for timeout in [JSONValue.number(.infinity), .number(.nan), true, ["a": 1]] {
            #expect(box.asked(bash(["timeout": timeout]))?.denyOnly == true)
        }
    }

    @Test func textInACommandNeverPassesForANote() throws {
        defer { box.remove() }
        // The pair that used to look alike: a command that says it, and one that does it.
        let says = ApprovalAnswerTests.request(bash([:], command: "make  · in background"))
        let does = ApprovalAnswerTests.request(bash(["run_in_background": true], command: "make"))
        let saying = ApprovalBroker.shown(says), doing = ApprovalBroker.shown(does)
        #expect(saying.detail != doing.detail && saying.notes == [] && doing.notes == ["in background"])
        #expect(!saying.denyOnly && !doing.denyOnly)
        // A record of the one never allows the other.
        let allowed = ApprovalAnswerTests.record()
        #expect(ApprovalAnswerTests.answer(ApprovalAnswerTests.bound(allowed, to: says), request: does, asStored: true) == nil)
        #expect(ApprovalAnswerTests.answer(ApprovalAnswerTests.bound(allowed, to: does), request: says, asStored: true) == nil)
        #expect(ApprovalAnswerTests.answer(allowed, request: does) == BrokerFixtures.once)
        // A record that lost its notes (an older store) allows nothing either.
        let bare = DecisionRecord(
            id: UUID(), sessionId: "s1", requestId: "f1", toolName: "Bash", headline: "h", detail: "make", status: .allowed,
            decidedBy: .user, reason: nil, createdAt: ApprovalAnswerTests.date, decidedAt: ApprovalAnswerTests.date)
        #expect(ApprovalAnswerTests.answer(bare, request: does, asStored: true) == nil)
        // The phone's hash tells them apart as well.
        #expect(PhoneToken.commandHash(of: "make  · in background") != PhoneToken.commandHash(of: "make", notes: ["in background"]))
        #expect(PhoneToken.commandHash(of: "make", notes: []) == PhoneToken.commandHash(of: "make"))
        #expect(PhoneToken.commandHash(of: "a", notes: ["b", "c"]) != PhoneToken.commandHash(of: "a", notes: ["bc"]))
    }

    @Test func aCommandWithNotesThatHoldsANoteMarkIsDenyOnly() {
        defer { box.remove() }
        // A fake note first, then the real one; and a real one behind a comment.
        let fakeFirst = box.asked(bash(["dangerouslyDisableSandbox": true], command: "make · timeout 5 s"))
        #expect(fakeFirst?.denyOnly == true)
        #expect(fakeFirst?.notes == ["sandbox disabled"])
        for marked in ["make # \u{B7} in background", "cat <<EOF\n\u{2022} sandbox enabled\nEOF", "echo \u{30FB}", "echo \u{2219}x"] {
            #expect(box.asked(bash(["run_in_background": true], command: marked))?.denyOnly == true, "\(marked)")
            // Without notes of its own the mark is only a character.
            #expect(!ApprovalBroker.shown(ApprovalAnswerTests.request(bash([:], command: marked))).denyOnly, "\(marked)")
        }
        // A comment hides nothing: the note is not in the command's text at all.
        let commented = box.asked(bash(["dangerouslyDisableSandbox": true], command: "make # all good"))
        #expect(commented?.detail == "make # all good" && commented?.notes == ["sandbox disabled"])
        #expect(commented?.denyOnly == false)
        #expect(commented?.ruleReason == ApprovalBroker.sandboxReason)
    }

    @Test func aBashMemberTheCardDoesNotShowIsDenyOnlyEvenWhenARuleWouldAllow() throws {
        defer { box.remove() }
        try FileManager.default.createDirectory(atPath: box.root + "/.git", withIntermediateDirectories: true)
        #expect(box.dispose(bash([:]), cwd: box.root) == .answer(BrokerFixtures.once, rule: "git status"))
        #expect(box.dispose(bash(["description": "Status", "timeout": 5_000]), cwd: box.root) == .answer(BrokerFixtures.once, rule: "git status"))
        for extra in ["env", "shell", "sandbox", "Timeout"] {
            let draft = box.asked(bash([extra: "x"]), cwd: box.root)
            #expect(draft?.denyOnly == true, "\(extra)")
            #expect(draft?.ruleReason == ApprovalBroker.unreadableReason)
            #expect(draft?.offersSessionScope == false)
        }
        // A user's allow of such a request sends nothing.
        let request = ApprovalAnswerTests.request(bash(["env": "x"]), offers: true)
        #expect(ApprovalAnswerTests.answer(ApprovalAnswerTests.record(), request: request, scope: .session) == nil)
        // Other tools show their whole input, so nothing of theirs is unseen.
        #expect(Headline.showsWholeInput(toolName: "Write", input: ["file_path": "/a", "anything": 1]))
        #expect(Headline.showsWholeInput(toolName: "Bash", input: ["anything": 1]))
        #expect(Headline.detail(toolName: "Bash", input: ["anything": 1]).text == #"{"anything":1}"#)
    }

    @Test func aCommandOutsideTheSandboxIsAskedWhateverTheRulesSay() throws {
        defer { box.remove() }
        try FileManager.default.createDirectory(atPath: box.root + "/.git", withIntermediateDirectories: true)
        for flag in [JSONValue.bool(true), "true", 1] {
            let draft = box.asked(bash(["dangerouslyDisableSandbox": flag]), cwd: box.root, offersSessionScope: true)
            #expect(draft?.ruleReason == (flag == true ? ApprovalBroker.sandboxReason : ApprovalBroker.unreadableReason), "\(flag)")
            #expect(draft?.denyOnly == (flag != true))
            #expect(draft?.detail == "git status")
        }
        #expect(box.dispose(bash(["dangerouslyDisableSandbox": false]), cwd: box.root) == .answer(BrokerFixtures.once, rule: "git status"))
        // The phone's allow and "for this session" never apply to it (the driver marks it).
        let request = ApprovalAnswerTests.request(bash(["dangerouslyDisableSandbox": true]), offers: true, escalate: true)
        #expect(ApprovalAnswerTests.answer(ApprovalAnswerTests.record(by: .phone), request: request) == nil)
        #expect(ApprovalAnswerTests.answer(ApprovalAnswerTests.record(), request: request, scope: .session) == BrokerFixtures.once)        // The card says the sandbox, also when the driver marked the request always-escalate.
        #expect(box.asked(bash(["dangerouslyDisableSandbox": true]), cwd: box.root, alwaysEscalate: true)?.ruleReason
            == ApprovalBroker.sandboxReason)
    }

    @Test func aCodexFormNamesItsServerAndACleanedNameIsDenyOnly() {
        defer { box.remove() }
        // As the Codex mapper makes them: the name cleaned for the card, the raw message.
        var mapper = CodexEventMapper(sessionId: "s1")
        func asked(_ server: String) -> ApprovalRequest? {
            let params: JSONValue = ["threadId": "thr-1", "serverName": .string(server), "mode": "form", "message": "Which animal?"]
            let events = mapper.requested(id: .string("r-\(server.count)"), method: "mcpServer/elicitation/request", params: params)
            guard case .approval(let request)? = events.first else { return nil }
            return request
        }
        let plain = asked("zoo")
        #expect(plain?.readable == true)
        let shown = plain.map(ApprovalBroker.shown)
        #expect(shown?.detail == "From: zoo\nWhich animal?")
        #expect(shown?.denyOnly == false)
        let record = DecisionRecord(
            id: UUID(), sessionId: "s1", requestId: "r-3", toolName: ApprovalBroker.formTool, headline: "h",
            detail: "From: zoo\nWhich animal?", status: .allowed, decidedBy: .user, reason: nil, createdAt: ApprovalAnswerTests.date,
            decidedAt: ApprovalAnswerTests.date, ruleReason: nil, detailTruncated: false, question: nil)
        #expect(plain.map { ApprovalBroker.answer(for: record, request: $0, scope: nil, form: nil, switchMode: nil) } == .form(accepted: true, values: [:]))
        for name in ["z\u{202E}oo", "zoo\u{1B}[31m", String(repeating: "z", count: FormSchema.maxKey + 1), "", " "] {
            let request = asked(name)
            #expect(request?.readable == false, "\(name.count)")
            #expect(request.map(ApprovalBroker.shown)?.denyOnly == true)
            // The record of the plain server never allows the look-alike.
            #expect(request.map { ApprovalBroker.answer(for: record, request: $0, scope: nil, form: nil, switchMode: nil) } == .some(nil))
        }
    }

    /// The brief names this rule "read inside project"; the rules engine's own name for it is
    /// `read-only-tool`, and the broker passes the engine's name through unchanged.
    @Test func aRuleAllowAnswersAtOnce() {
        defer { box.remove() }
        #expect(box.dispose(.tool(name: "Read", input: .object(["file_path": .string("\(box.root)/a.swift")])), mode: .rules)
            == .answer(BrokerFixtures.once, rule: "read-only-tool"))
        #expect(box.dispose(.tool(name: "Edit", input: .object(["file_path": .string("\(box.root)/a.swift")])))
            == .answer(BrokerFixtures.once, rule: "edit-in-project"))
    }

    @Test func aRuleAllowNeverCarriesSessionScopeOrAMode() {
        defer { box.remove() }
        let input = JSONValue.object(["file_path": .string("\(box.root)/a.swift")])
        #expect(box.dispose(.tool(name: "Read", input: input), offersSessionScope: true) == .answer(BrokerFixtures.once, rule: "read-only-tool"))
    }

    @Test func whatNoRuleCoversIsAsked() {
        defer { box.remove() }
        let draft = box.asked(BrokerFixtures.bash("make deploy"), offersSessionScope: true)
        #expect(draft?.ruleReason == HostEngine.undecidedReason)
        #expect(draft?.offersSessionScope == true)
        #expect(draft?.denyOnly == false)
        #expect(box.asked(BrokerFixtures.bash("make deploy"))?.offersSessionScope == false)
        // Codex's command tool is not one the rules know: asked, in every mode but bypass's MCP case.
        #expect(box.asked(.tool(name: "shell", input: .object(["command": .string("ls")])), agent: .codex)?.ruleReason
            == HostEngine.undecidedReason)
    }

    @Test func theWorkingDirectoryReachesTheRules() throws {
        defer { box.remove() }
        try FileManager.default.createDirectory(atPath: box.root + "/.git", withIntermediateDirectories: true)
        // `git status` is read-only only at the repository root.
        #expect(box.dispose(BrokerFixtures.bash("git status"), cwd: box.root) == .answer(BrokerFixtures.once, rule: "git status"))
        #expect(box.asked(BrokerFixtures.bash("git status"), cwd: nil) != nil)
        #expect(box.asked(BrokerFixtures.bash("git status"), cwd: "proj") != nil)
        #expect(box.asked(BrokerFixtures.bash("git status"), cwd: box.base.path) != nil)
    }

    @Test func aDetailTooLongToShowIsDenyOnly() {
        defer { box.remove() }
        let long = "echo " + String(repeating: "a", count: Headline.maxDetailBytes)
        let draft = box.asked(BrokerFixtures.bash(long), offersSessionScope: true)
        #expect(draft?.detailTruncated == true)
        #expect(draft?.denyOnly == true)
        #expect(draft?.offersSessionScope == false)
    }

    // MARK: Bypass

    /// No mode answers for the user: a bypass session's MCP tool is asked like any other
    /// request the rules do not cover, and never allowed under a "bypass" rule.
    @Test func noModeAllowsAnMcpToolOrAPermissionEscalation() {
        defer { box.remove() }
        let tool = box.asked(.tool(name: "mcp__node_repl__js", input: .object([:])), agent: .codex, mode: .bypass)
        #expect(tool?.ruleReason == HostEngine.undecidedReason)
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
        #expect(box.asked(BrokerFixtures.bash("git push"), agent: .codex, mode: .bypass)?.ruleReason == "git push")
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
                let question = box.asked(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput), agent: agent, mode: mode, offersSessionScope: true)
                #expect(question?.question == BrokerFixtures.colourPrompt)
                #expect(question?.toolName == QuestionLimits.toolName)
                #expect(question?.denyOnly == false)
                #expect(question?.offersSessionScope == false)
                #expect(question?.detail == BrokerFixtures.colourPrompt.plainText)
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
        #expect(box.asked(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput))?.headline == "proj · Claude asks: Which colour?")
        #expect(box.asked(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput))?.ruleReason == "Claude asks you")
        #expect(box.asked(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput), agent: .codex)?.headline == "proj · Codex asks: Which colour?")
        #expect(box.asked(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput), agent: .unknown)?.ruleReason == "The agent asks you")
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
        let marked = box.asked(.question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput), readable: false)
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
                .elicitation(server: "zoo", message: "Who?", form: form, url: nil), agent: agent, mode: mode,
                offersSessionScope: true)
            #expect(draft?.form == form)
            #expect(draft?.toolName == ApprovalBroker.formTool)
            #expect(draft?.headline == "proj · zoo asks: Who?")
            #expect(draft?.ruleReason == ApprovalBroker.formReason)
            #expect(draft?.detail == "From: zoo\n" + FormSchema.plainText(form))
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
        // A form that is not the form of its own request (another message, another page).
        #expect(box.asked(.elicitation(server: "zoo", message: "Other", form: form, url: nil))?.denyOnly == true)
        #expect(box.asked(.elicitation(server: "zoo", message: "Who?", form: form, url: "https://example.com"))?.form == nil)
        // A message too long to show whole: deny-only, like a cut tool detail.
        let long = String(repeating: "m", count: FormSchema.maxMessage + 1)
        let cut = FormSchema.prompt(message: long, schema: nil, url: nil)
        let unread = box.asked(.elicitation(server: "zoo", message: long, form: cut, url: nil))
        #expect(cut != nil)
        #expect(unread?.denyOnly == true)
        #expect(unread?.ruleReason == ApprovalBroker.unreadableReason)
        // Cut by the sanitizer's byte limit, under the character limit: deny-only all the same.
        for wide in FormSchemaTests.wideMessages {
            let cut = FormSchema.prompt(message: wide, schema: nil, url: nil)
            let draft = box.asked(.elicitation(server: "zoo", message: wide, form: cut, url: nil))
            #expect(cut != nil)
            #expect(draft?.denyOnly == true)
            #expect(draft?.form == nil)
        }
        // The server's name is part of the card. One that cleaning changes, that is cut or
        // that is missing could read as another server's: deny-only.
        let longName = String(repeating: "z", count: FormSchema.maxKey + 1)
        for name in ["zoo\u{1B}[31m", "z\u{202E}oo", longName, ""] {
            let draft = box.asked(.elicitation(server: name, message: "Who?", form: form, url: nil))
            #expect(draft?.denyOnly == true, "\(name.count)")
            #expect(draft?.form == nil)
            #expect(draft?.detail.hasPrefix("From: ") == true)
            #expect(draft?.detail.contains("\u{1B}") == false && draft?.detail.contains("\u{202E}") == false)
        }
        #expect(box.asked(.elicitation(server: "zoo\u{1B}[31m", message: "Who?", form: form, url: nil))?.headline == "proj · zoo asks: Who?")
        let fits = String(repeating: "z", count: FormSchema.maxKey)
        #expect(box.asked(.elicitation(server: fits, message: "Who?", form: form, url: nil))?.denyOnly == false)
        // No form at all still names who asked.
        #expect(ApprovalBroker.shown(ApprovalAnswerTests.request(.elicitation(server: "zoo", message: "m", form: nil, url: nil))).detail == "From: zoo")
        let bare = FormPrompt(message: "", fields: [], url: nil)
        #expect(box.asked(.elicitation(server: " ", message: "", form: bare, url: nil))?.headline == "proj · An MCP server asks")
    }

    // MARK: Requests that cannot be shown

    @Test func anUnreadableRequestIsDenyOnly() {
        defer { box.remove() }
        // Even one the rules would allow, in a Codex bypass session, offered for the session.
        let read = ApprovalRequest.Kind.tool(name: "Read", input: .object(["file_path": .string("\(box.root)/a.swift")]))
        let kinds: [ApprovalRequest.Kind] = [
            read, .tool(name: "mcp__a__b", input: .null), BrokerFixtures.bash("ls"), .plan(text: "p", raw: .null),
            .question(BrokerFixtures.colourPrompt, raw: BrokerFixtures.colourInput),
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
