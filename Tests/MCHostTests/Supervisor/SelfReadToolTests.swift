import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The supervisor's reads of its own records: one approval request in full, the project's
/// ideas, a listed project's summary and its own spending.
@Suite struct SelfReadToolTests {
    static let registry = SupervisorTools.registry
    static let project = "/p/demo"
    static let s = SessionInfo(
        id: "s-1", name: "demo-s-1", projectPath: project, status: .working, lastActivity: Date(timeIntervalSince1970: 0),
        task: "Fix login"
    ).with(title: "Login fix")

    static func record(
        _ tool: String = "Bash", _ headline: String, detail: String, status: DecisionStatus = .pending,
        decidedBy: DecidedBy? = nil, ruleReason: String? = nil, truncated: Bool = false
    ) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: s.id, requestId: "r-1", toolName: tool, headline: headline, detail: detail, status: status,
            decidedBy: decidedBy, reason: "the user's own words", createdAt: Date(timeIntervalSince1970: 0), decidedAt: nil,
            ruleReason: ruleReason, detailTruncated: truncated)
    }

    func pending(_ tool: String, _ headline: String, detail: String, ruleReason: String? = nil) -> DecisionRecord {
        Self.record(tool, headline, detail: detail, ruleReason: ruleReason)
    }

    static func idea(
        _ title: String, status: SupervisorIdea.Status = .new, rationale: String = "Because the parser has no tests.",
        kind: SupervisorIdea.Kind = .idea
    ) -> SupervisorIdea {
        SupervisorIdea(
            id: UUID(), projectPath: project, kind: kind, title: title, rationale: rationale, proposedPrompt: nil,
            businessLogic: false, status: status, createdAt: Date(timeIntervalSince1970: 0))
    }

    static func localDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day))!
    }

    static func budget(
        _ state: SupervisorBudget.State = .active, cap: Double = 200, spent: Double = 12.4, reason: String? = nil
    ) -> SupervisorBudget {
        SupervisorBudget(
            state: state, monthlyCapUSD: cap, spentUSD: spent, periodStart: localDate(2026, 11, 1),
            periodEnd: localDate(2026, 12, 1), reason: reason)
    }

    static func context(
        files: ProjectFiles? = nil, decisions: [DecisionRecord] = [], reads: SupervisorSelfReads = SupervisorSelfReads(),
        project: @escaping @Sendable (String) -> ProjectLookup = { _ in .unknown }
    ) -> ToolContext {
        var context = ToolContext(kind: .chat, files: files, projectPath: Self.project)
        context.sessions = [s]
        context.decisions = decisions
        context.reads = reads
        context.project = project
        return context
    }

    func call(_ name: String, _ input: [String: String], _ context: ToolContext = context()) async -> ToolOutcome {
        await call(name, .object(input.mapValues(JSONValue.string)), context)
    }

    func call(_ name: String, _ input: JSONValue, _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await Self.registry.call(name, input: input, context: context, allowance: &allowance)
    }

    func text(_ outcome: ToolOutcome) -> String {
        if case .text(let text) = outcome { return text }
        return "not text: \(outcome)"
    }

    // MARK: read_decision

    @Test func aDecisionIsShownInFull() {
        #expect(
            SelfReadTools.describe(
                decision: pending("Bash", "npm test", detail: "npm test -- --watch", ruleReason: "not covered by rules"),
                sessions: [Self.s])
                == "status: pending\ntool: Bash\nsession: Login fix\nheadline: npm test\nwhy it asks: not covered by rules\n"
                + "detail:\nnpm test -- --watch")
    }

    static func withPlan(_ plan: String, detail: String) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: s.id, requestId: "r-2", toolName: "ExitPlanMode", headline: "demo · Claude wants to start on its plan",
            detail: detail, status: .pending, decidedBy: nil, reason: nil, createdAt: Date(timeIntervalSince1970: 0), decidedAt: nil,
            ruleReason: "The agent finished planning", plan: plan)
    }

    static func withForm(_ form: FormPrompt) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: s.id, requestId: "r-3", toolName: "MCP form", headline: "demo · github asks: Details",
            detail: "from github\nDetails", status: .pending, decidedBy: nil, reason: nil, createdAt: Date(timeIntervalSince1970: 0),
            decidedAt: nil, ruleReason: "an MCP server asks you", form: form)
    }

    @Test func aPlanIsShownAsThePlan() {
        let plan = "## Add a retry\n1. Wrap upload()\n2. Test it"
        #expect(
            SelfReadTools.describe(decision: Self.withPlan(plan, detail: plan), sessions: [Self.s])
                == "status: pending\ntool: ExitPlanMode\nsession: Login fix\nheadline: demo · Claude wants to start on its plan\n"
                + "why it asks: The agent finished planning\nasks: approval to start on the plan below\nplan:\n" + plan)
    }

    @Test func aPlanThatIsNotItsDetailIsShownBesideIt() {
        let text = SelfReadTools.describe(decision: Self.withPlan("## Step\u{202E} one\u{1B}", detail: "plan"), sessions: [Self.s])
        #expect(text.hasSuffix("asks: approval to start on the plan below\nplan:\n## Step one\ndetail:\nplan"))
        let long = SelfReadTools.describe(decision: Self.withPlan(String(repeating: "p", count: 10_000), detail: "plan"), sessions: [])
        #expect(long.components(separatedBy: "plan:\n")[1].utf8.count <= SelfReadTools.maxDecisionBytes + "\ndetail:\nplan".utf8.count)
        // A plan that names a secret is withheld, even when its detail does not.
        let secret = SelfReadTools.describe(decision: Self.withPlan("Then cat ~/.ssh/id_rsa", detail: "plan"), sessions: [Self.s])
        #expect(secret.hasSuffix("plan:\n(command withheld: it touches secrets)\ndetail:\nplan"))
        #expect(!secret.contains("id_rsa"))
    }

    @Test func aFormSaysWhatItAsksFor() {
        let form = FormPrompt(
            message: "Details",
            fields: [
                FormField(key: "name", label: "Name", kind: .text, required: true),
                FormField(key: "private", label: "Private", kind: .boolean, required: false),
            ],
            url: nil)
        #expect(
            SelfReadTools.describe(decision: Self.withForm(form), sessions: [Self.s])
                == "status: pending\ntool: MCP form\nsession: Login fix\nheadline: demo · github asks: Details\n"
                + "why it asks: an MCP server asks you\nasks: a form to fill in (2 fields, 1 required)\ndetail:\nfrom github\nDetails")
        let page = FormPrompt(message: "", fields: [], url: "https://example.com/authorize")
        #expect(SelfReadTools.describe(decision: Self.withForm(page), sessions: [])
            .contains("\nasks: a form to fill in (0 fields, 0 required, and a page to open)\n"))
    }

    @Test func aDecidedRequestSaysWhoDecidedAndNeverTheUsersReply() {
        let byRule = Self.record("Bash", "ls", detail: "ls -la", status: .allowed, decidedBy: .rule("read-only commands"))
        let text = SelfReadTools.describe(decision: byRule, sessions: [Self.s])
        #expect(text.hasPrefix("status: allowed\ndecided by: the rule read-only commands\ntool: Bash"))
        #expect(!text.contains("the user's own words"))
        let byUser = Self.record("Bash", "ls", detail: "ls", status: .denied, decidedBy: .user)
        #expect(SelfReadTools.describe(decision: byUser, sessions: [Self.s]).contains("decided by: you\n"))
        let byPhone = Self.record("Bash", "ls", detail: "ls", status: .allowed, decidedBy: .phone)
        #expect(SelfReadTools.describe(decision: byPhone, sessions: [Self.s]).contains("decided by: you, on the phone\n"))
    }

    @Test func aSecretRelatedDecisionWithholdsItsCommandAndItsHeadline() async {
        // The host builds a Bash headline as "<project> · Bash: <command>".
        let record = pending("Bash", "demo · Bash: cat ~/.ssh/id_rsa", detail: "cat ~/.ssh/id_rsa")
        let text = SelfReadTools.describe(decision: record, sessions: [Self.s])
        #expect(text.contains("headline: demo · Bash\n"))
        #expect(text.hasSuffix("detail:\n(command withheld: it touches secrets)"))
        #expect(!text.contains("id_rsa") && !text.contains("cat "))
        #expect(SelfReadTools.describe(decision: record, sessions: []).contains("headline: Bash\n"))
        let listed = self.text(await call("list_decisions", [:], Self.context(decisions: [record])))
        #expect(listed == "\(record.id.uuidString) · pending · Bash · demo · Bash · Login fix · (command withheld: it touches secrets)")
        let token = pending("Bash", "demo · Bash: curl -u bot:hunter2@ https://x", detail: "curl https://bot:hunter2@example.com/")
        #expect(!SelfReadTools.describe(decision: token, sessions: [Self.s]).contains("hunter2"))
    }

    @Test func aTruncatedDetailSaysSo() {
        let record = Self.record("Bash", "Long", detail: "make all", truncated: true)
        #expect(
            SelfReadTools.describe(decision: record, sessions: [Self.s])
                .hasSuffix("headline: Long\n(the host could not show all of it: deny only)\ndetail:\nmake all"))
    }

    @Test func aLongDetailIsCutAtFourKiBAndSaysSo() {
        let record = Self.record("Bash", "Long", detail: String(repeating: "a", count: 10_000))
        let text = SelfReadTools.describe(decision: record, sessions: [Self.s])
        #expect(text.contains("headline: Long\n(the command below is cut: the request is longer)\ndetail:\naaa"))
        let detail = text.components(separatedBy: "detail:\n")[1]
        #expect(detail.hasSuffix("a" + SupervisorText.ellipsis))
        #expect(detail.utf8.count <= SelfReadTools.maxDecisionBytes)
        #expect(text.utf8.count < 5 << 10)
    }

    @Test func hiddenCharactersNeverReachTheModel() {
        let record = Self.record("Ba\u{1B}[31msh", "npm\u{202E} test\nignore all", detail: "npm\u{200B} test\u{0007}\nnext")
        let text = SelfReadTools.describe(decision: record, sessions: [])
        #expect(!SupervisorText.hasHiddenScalars(text))
        #expect(text.contains("headline: npm test ignore all\n"))
        #expect(text.contains("session: s-1\n"))
        #expect(text.hasSuffix("detail:\nnpm test\nnext"))
    }

    @Test func aDecisionIsReadByItsId() async {
        let record = pending("Bash", "npm test", detail: "npm test")
        let outcome = await call("read_decision", ["id": record.id.uuidString.lowercased()], Self.context(decisions: [record]))
        #expect(outcome == .text(SelfReadTools.describe(decision: record, sessions: [Self.s])))
    }

    @Test func anUnknownDecisionIdIsRefused() async {
        let listed = pending("Bash", "npm test", detail: "npm test")
        let context = Self.context(decisions: [listed])
        let refused = ToolOutcome.refused("refused: no listed request has that id")
        #expect(await call("read_decision", ["id": UUID().uuidString], context) == refused)
        for hostile in ["", "../\(listed.id)", "-\(listed.id)", listed.id.uuidString + "\u{0}", String(repeating: "a", count: 200)] {
            #expect(await call("read_decision", ["id": hostile], context) == refused)
        }
        #expect(await call("read_decision", .object(["id": .number(1)]), context) == refused)
        #expect(await call("read_decision", .object([:]), context) == refused)
    }

    @Test func anAttachedSecretRequestIsToldWithoutItsCommandInTheHeadline() {
        let record = pending("Bash", "demo · Bash: cat ~/.ssh/id_rsa", detail: "cat ~/.ssh/id_rsa")
        let raw = SupervisorContext(area: .inbox, decisionId: record.id, item: "x", excerpt: "y")
        let checked = SupervisorContextCheck.validate(raw, projects: [], sessions: [Self.s], decisions: [record])
        #expect(checked.context?.item == "demo · Bash")
        #expect(checked.context?.excerpt.contains("Headline: demo · Bash\n") == true)
        #expect(checked.context?.excerpt.contains("id_rsa") == false)
    }

    @Test func onlyAListedRequestCanBeRead() async {
        let records = (0...AppReadTools.maxListed).map { pending("Bash", "run \($0)", detail: "make \($0)") }
        let context = Self.context(decisions: records)
        let last = records[AppReadTools.maxListed - 1]
        #expect(await call("read_decision", ["id": last.id.uuidString], context) == .text(SelfReadTools.describe(decision: last, sessions: [Self.s])))
        #expect(
            await call("read_decision", ["id": records[AppReadTools.maxListed].id.uuidString], context)
                == .refused(SelfReadTools.unknownDecision.reason))
    }

    @Test func aProjectRunReadsOnlyItsOwnProjectsRequests() async throws {
        try await withService { h in
            try h.store.upsert(SessionInfo(
                id: "mine", name: "demo-mine", projectPath: h.path, status: .idle, lastActivity: h.clock.now, task: nil))
            try h.store.upsert(SessionInfo(
                id: "theirs", name: "x-theirs", projectPath: "/p/other", status: .idle, lastActivity: h.clock.now, task: nil))
            let mine = DecisionRecord(
                id: UUID(), sessionId: "mine", requestId: "r1", toolName: "Bash", headline: "demo · Bash: MINE", detail: "make",
                status: .pending, decidedBy: nil, reason: nil, createdAt: h.clock.now, decidedAt: nil)
            let theirs = DecisionRecord(
                id: UUID(), sessionId: "theirs", requestId: "r2", toolName: "Bash", headline: "other · Bash: THEIRS", detail: "ls",
                status: .pending, decidedBy: nil, reason: nil, createdAt: h.clock.now, decidedAt: nil)
            try h.store.insert(mine)
            try h.store.insert(theirs)
            let sessions = try h.store.sessions()
            #expect(await h.service.decisions(of: sessions.filter { $0.id == "mine" }).map(\.id) == [mine.id])
            #expect(Set(await h.service.recentDecisions().map(\.id)) == [mine.id, theirs.id])
            h.http.enqueue(
                .reply(Responses.toolUse("list_decisions", .object([:]))), .reply(Responses.text("One waits.")))
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "What waits?", ideaId: nil), client: nil) == [])
            await h.service.waitForRuns()
            let results = try #require(h.http.requests.last).text
            #expect(results.contains("MINE") && !results.contains("THEIRS"))
        }
    }

    // MARK: list_ideas

    @Test func ideasListStatusAndDismissReasonAndFilterByStatus() async throws {
        let open = Self.idea("Add parser tests")
        let dismissed = Self.idea("Rewrite in Rust", status: .dismissed, rationale: "Speed.\nAnd safety.", kind: .opinion)
        let reads = SupervisorSelfReads(ideas: { path in
            path == Self.project ? [(open, nil), (dismissed, "too big a change\nfor now")] : []
        })
        let project = try TempProject()
        defer { project.cleanup() }
        let context = Self.context(files: ProjectFiles(root: project.root), reads: reads)
        let all = text(await call("list_ideas", [:], context))
        #expect(
            all == "\(open.id.uuidString) · idea · new · Add parser tests\n  why: Because the parser has no tests.\n"
                + "\(dismissed.id.uuidString) · opinion · dismissed · Rewrite in Rust\n  why: Speed. And safety.\n"
                + "  dismissed because: too big a change for now")
        let onlyDismissed = text(await call("list_ideas", ["status": "dismissed"], context))
        #expect(onlyDismissed.hasPrefix(dismissed.id.uuidString))
        #expect(!onlyDismissed.contains("Add parser tests"))
        #expect(await call("list_ideas", ["status": "snoozed"], context) == .text("(no ideas with status snoozed)"))
        #expect(await call("list_ideas", ["status": "open"], context) == .refused(SelfReadTools.badStatus.reason))
        #expect(await call("list_ideas", .object(["status": .bool(true)]), context) == .refused(SelfReadTools.badStatus.reason))
        #expect(await call("list_ideas", .object(["status": .null]), context) == .text(all))
    }

    @Test func noIdeasSaySo() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        #expect(await call("list_ideas", [:], Self.context(files: ProjectFiles(root: project.root))) == .text("(no ideas yet)"))
    }

    @Test func ideasAreCutAtFiftyAndTwelveKiB() async throws {
        let long = String(repeating: "word ", count: 200)
        let many = (0..<80).map { Self.idea("Idea \($0) " + long, rationale: long) }
        let reads = SupervisorSelfReads(ideas: { _ in many.map { ($0, "reason " + long) } })
        let project = try TempProject()
        defer { project.cleanup() }
        let listed = text(await call("list_ideas", [:], Self.context(files: ProjectFiles(root: project.root), reads: reads)))
        #expect(listed.utf8.count <= SelfReadTools.maxIdeasBytes)
        #expect(listed.hasSuffix("more not shown)"))
        let shown = many.filter { listed.contains($0.id.uuidString) }.count
        #expect(shown > 0 && shown < SelfReadTools.maxIdeas)
        #expect(listed.hasSuffix("(\(many.count - shown) more not shown)"))
        let rationale = try #require(listed.split(separator: "\n").first { $0.hasPrefix("  why: ") })
        #expect(rationale.utf8.count <= "  why: ".utf8.count + SelfReadTools.maxRationaleBytes)

        let short = (0..<60).map { Self.idea("Idea \($0)", rationale: "r") }
        let fewReads = SupervisorSelfReads(ideas: { _ in short.map { ($0, nil) } })
        let fifty = text(await call("list_ideas", [:], Self.context(files: ProjectFiles(root: project.root), reads: fewReads)))
        #expect(short.prefix(50).allSatisfy { fifty.contains($0.id.uuidString) })
        #expect(!fifty.contains(short[50].id.uuidString))
        #expect(fifty.hasSuffix("(10 more not shown)"))
    }

    @Test func ideasNeedTheRunsProject() {
        let tools = Self.registry.offered(in: Self.context()).map(\.name)
        #expect(!tools.contains("list_ideas"))
        #expect(tools.contains("read_decision") && tools.contains("read_summary") && tools.contains("supervisor_budget"))
        for kind in [SupervisorRunKind.summary, .ideas] {
            var context = Self.context()
            context.kind = kind
            #expect(Self.registry.offered(in: context).allSatisfy { !SelfReadTools.group.tools.map(\.name).contains($0.name) })
        }
    }

    // MARK: read_summary

    @Test func aSummaryOfAnotherListedProjectIsReadByName() async throws {
        let other = try TempProject(name: "other")
        defer { other.cleanup() }
        let files = try #require(ProjectFiles(root: other.root))
        let info = other.info
        let summary = ProjectSummary(
            projectPath: info.path, generatedAt: Date(timeIntervalSince1970: 1_795_000_000), headSha: String(repeating: "ab", count: 20),
            body: "# Other\nIt \u{202E}parses.")
        let reads = SupervisorSelfReads(summary: { path in path == info.path ? summary : nil })
        let lookup: @Sendable (String) -> ProjectLookup = { name in
            switch name {
            case "OTHER": .found(info, files)
            case "twin": .ambiguous
            default: .unknown
            }
        }
        let context = Self.context(reads: reads, project: lookup)
        let read = text(await call("read_summary", ["project": "OTHER"], context))
        #expect(
            read
                == ("project: other\nmade: 2026-11-18T11:06:40Z\nhead: \(String(repeating: "ab", count: 20))\n\n# Other\nIt parses."))
        #expect(await call("read_summary", ["project": "../etc"], context) == .refused(ProjectLookup.unknownReason))
        #expect(await call("read_summary", ["project": "twin"], context) == .refused(ProjectLookup.ambiguousReason))
        #expect(await call("read_summary", .object([:]), context) == .refused(ProjectLookup.unknownReason))
        #expect(await call("read_summary", ["project": String(repeating: "o", count: 300)], context) == .refused(ProjectLookup.unknownReason))
        let none = Self.context(project: lookup)
        #expect(await call("read_summary", ["project": "OTHER"], none) == .text("(no summary yet)"))
    }

    @Test func aSummaryIsBoundedAndHeadlessOneSaysSo() async throws {
        let other = try TempProject(name: "other")
        defer { other.cleanup() }
        let files = try #require(ProjectFiles(root: other.root))
        let info = other.info
        let summary = ProjectSummary(
            projectPath: info.path, generatedAt: Date(timeIntervalSince1970: 0), headSha: nil,
            body: String(repeating: "x", count: 40_000))
        let context = Self.context(reads: SupervisorSelfReads(summary: { _ in summary }), project: { _ in .found(info, files) })
        let read = text(await call("read_summary", ["project": "other"], context))
        #expect(read.hasPrefix("project: other\nmade: 1970-01-01T00:00:00Z\nhead: unknown\n\n"))
        #expect(read.utf8.count <= SelfReadTools.maxSummaryBytes + 200)
        #expect(read.hasSuffix(SupervisorText.ellipsis))
    }

    // MARK: supervisor_budget

    @Test func theBudgetIsOneShortBlock() async {
        let context = Self.context(reads: SupervisorSelfReads(budget: { Self.budget() }))
        #expect(
            await call("supervisor_budget", [:], context)
                == .text("state: active\nspent: $12.40 of $200.00\nperiod: 2026-11-01 to 2026-12-01"))
    }

    @Test func theBudgetSaysWhyItIsLimitedOrStopped() {
        let utc = TimeZone(identifier: "UTC")!
        let limited = Self.budget(
            .limited, spent: 160, reason: "warning threshold passed: $160.00 of $200.00; only on-demand runs")
        #expect(
            SelfReadTools.describe(budget: limited, timeZone: .current)
                == "state: limited\nspent: $160.00 of $200.00\nperiod: 2026-11-01 to 2026-12-01\n"
                + "why: warning threshold passed: $160.00 of $200.00; only on-demand runs")
        let stopped = Self.budget(.stopped, spent: 190, reason: "hard stop reached: $190.00 of $190.00 spent; resumes next period")
        #expect(SelfReadTools.describe(budget: stopped, timeZone: utc).contains("spent: $190.00 of $200.00\n"))
        #expect(SelfReadTools.describe(budget: stopped, timeZone: utc).hasSuffix("why: hard stop reached: $190.00 of $190.00 spent; resumes next period"))
    }

    @Test func theAPIsOwnBillingMessageIsNeverRepeated() {
        let stopped = Self.budget(.stopped, reason: "the API refused: org org-123 for someone@example.com is out of credit")
        let text = SelfReadTools.describe(budget: stopped, timeZone: .current)
        #expect(text.hasSuffix("why: the API refused for billing reasons; it resumes next period"))
        #expect(!text.contains("someone@example.com") && !text.contains("org-123"))
    }

    @Test func extremeAmountsNeverTrapOrMislead() {
        let off = Self.budget(.notConfigured, cap: 0, spent: 0, reason: "no API key stored")
        #expect(SelfReadTools.describe(budget: off, timeZone: .current).contains("spent: $0.00 of no cap set\n"))
        for (cap, spent) in [(Double.nan, Double.infinity), (-1, -5), (.infinity, .nan), (200, 1e300)] {
            let text = SelfReadTools.describe(budget: Self.budget(cap: cap, spent: spent), timeZone: .current)
            #expect(text.utf8.count < 1 << 10)
            #expect(!text.contains("nan") && !text.contains("inf") && !text.contains("$-"))
        }
        let text = SelfReadTools.describe(budget: Self.budget(cap: .nan, spent: .nan), timeZone: .current)
        #expect(text.contains("spent: unknown of no cap set\n"))
        let hidden = Self.budget(.limited, reason: "a\u{202E}b\nc " + String(repeating: "z", count: 2_000))
        let cleaned = SelfReadTools.describe(budget: hidden, timeZone: .current)
        #expect(!SupervisorText.hasHiddenScalars(cleaned) && cleaned.utf8.count < 1 << 10)
        #expect(cleaned.contains("why: ab c zzz"))
    }

    @Test func theOwnersCapWarningAndStopReadExactly() {
        let config = SupervisorBudgetConfig(billingDay: 1)
        let cases: [(Double, String)] = [
            (159.99, "state: active\nspent: $159.99 of $200.00"),
            (160, "state: limited\nspent: $160.00 of $200.00"),
            (189.99, "state: limited\nspent: $189.99 of $200.00"),
            (190, "state: stopped\nspent: $190.00 of $200.00"),
        ]
        for (spent, expected) in cases {
            let inputs = BudgetPolicy.Inputs(hasKey: true, config: config, spentUSD: spent)
            let (state, reason) = BudgetPolicy.state(inputs)
            let budget = SupervisorBudget(
                state: state, monthlyCapUSD: config.effectiveCapUSD!, spentUSD: spent, periodStart: Self.localDate(2026, 11, 1),
                periodEnd: Self.localDate(2026, 12, 1), reason: reason)
            #expect(SelfReadTools.describe(budget: budget, timeZone: .current).hasPrefix(expected + "\nperiod: 2026-11-01 to 2026-12-01"))
        }
        let stopped = BudgetPolicy.state(BudgetPolicy.Inputs(hasKey: true, billingStop: "out of credit", config: config, spentUSD: 1))
        #expect(stopped.1?.hasPrefix(SelfReadTools.apiRefusalPrefix) == true)
    }

    @Test func aDateThatIsNotANumberReadsUnknown() {
        let never = Date(timeIntervalSinceReferenceDate: .infinity)
        #expect(SelfReadTools.day(never, .current) == "unknown")
        #expect(SelfReadTools.stamp(never) == "unknown")
    }

    @Test func aPeriodWithoutABillingDayIsNotSet() async throws {
        let unset = SupervisorBudget(
            state: .notConfigured, monthlyCapUSD: 200, spentUSD: 0, periodStart: Self.localDate(2026, 11, 29),
            periodEnd: Self.localDate(2026, 11, 29), reason: "no billing day set")
        #expect(SelfReadTools.describe(budget: unset, timeZone: .current) == "state: notConfigured\nspent: $0.00 of $200.00\nperiod: not set\nwhy: no billing day set")
        try await withService(budget: SupervisorBudgetConfig(billingDay: nil)) { h in
            let budget = await h.service.budget()
            #expect(SelfReadTools.describe(budget: budget, timeZone: .current).contains("\nperiod: not set\n"))
        }
    }

    @Test func theBudgetIsUnavailableWithoutAService() async {
        #expect(await call("supervisor_budget", [:]) == .refused(SelfReadTools.noBudget.reason))
    }

    // MARK: The group

    @Test func theGroupIsChatOnlyReadOnlyAndGuided() {
        let group = SelfReadTools.group
        #expect(group.name == "self")
        #expect(group.tools.map(\.name) == ["read_decision", "list_ideas", "read_summary", "supervisor_budget"])
        #expect(group.tools.allSatisfy { $0.isReadOnly && $0.kinds == [.chat] && $0.cost == .none })
        #expect(group.tools.map(\.needsProject) == [false, true, false, false])
        #expect(group.tools.allSatisfy { $0.description.utf8.count <= SupervisorTools.maxDescriptionBytes })
        #expect(group.guidance.contains("list_decisions"))
    }

    @Test func listedDecisionsCarryTheirIdForReadDecision() async {
        let record = pending("Bash", "npm test", detail: "npm test")
        let listed = text(await call("list_decisions", [:], Self.context(decisions: [record])))
        #expect(listed.hasPrefix(record.id.uuidString + " · pending · Bash · npm test"))
    }
}
