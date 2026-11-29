import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension ServiceHarness {
    /// Opens the project for a new recorder and returns it with the replies.
    func open() async -> (OutboxRecorder, [ServerMessage]) {
        let recorder = OutboxRecorder()
        let replies = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
        return (recorder, replies)
    }

    func ledgerRows() throws -> [(status: String, charged: Double, error: String?)] {
        try store.rawDatabase.query("SELECT status, charged_usd, error FROM supervisor_runs ORDER BY rowid") {
            (try $0.text(0), $0.real(1), try $0.optionalText(2))
        }
    }

    /// Records `usd` as already spent this period.
    func prefill(_ usd: Double) throws {
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status, charged_usd) VALUES (?, ?, 'summary', 'onDemand', 'm', ?, 'ok', ?)",
            [.text(UUID().uuidString), .text(path), .real(clock.now.timeIntervalSince1970), .real(usd)])
    }

    func trigger(_ name: String, _ sql: String) throws {
        try store.rawDatabase.execute("CREATE TRIGGER \(name) \(sql) BEGIN SELECT RAISE(ABORT, 'broken'); END")
    }

    func idea(_ title: String = "Cache it", prompt: String? = "Add a cache", status: SupervisorIdea.Status = .new) throws -> SupervisorIdea {
        let idea = SupervisorIdea(
            id: UUID(), projectPath: path, kind: .idea, title: title, rationale: "R", proposedPrompt: prompt,
            businessLogic: false, status: status, createdAt: clock.now)
        try SupervisorStore(store: store).insert(idea, runId: UUID())
        return idea
    }
}

@Suite struct SupervisorServiceTests {
    @Test func openingAProject() async throws {
        try await withService { h in
            #expect(await h.service.handle(.openProject(projectPath: h.path), client: nil) == [.error("no client channel")])
            #expect(await h.service.handle(.openProject(projectPath: "/elsewhere"), client: ClientOutbox())
                == [.error("unknown project")])
            let (recorder, replies) = await h.open()
            defer { recorder.stop() }
            #expect(replies.count == 2)
            #expect(replies[0] == .projectState(ProjectSupervisorState(projectPath: h.path, summary: nil, ideas: [], thread: [], busy: false)))
            let budget = try #require(replies[1].budgetValue)
            #expect(budget.state == .active && budget.spentUSD == 0 && budget.monthlyCapUSD == 200 && budget.reason == nil)
            #expect(budget.periodStart == TestCalendar.date(2027, 1, 1) && budget.periodEnd == TestCalendar.date(2027, 2, 1))
            #expect(await h.service.subscriberCount == 1)
            #expect(await h.service.handle(.closeProject(projectPath: h.path), client: recorder.outbox) == [])
            #expect(await h.service.handle(.closeProject(projectPath: h.path), client: nil) == [])
            #expect(await h.service.subscriberCount == 0)
            #expect(await h.service.handle(.listProjects, client: nil) == [.error("not a supervisor message")])
        }
    }

    @Test func refreshingTheSummary() async throws {
        try await withService(timeline: { _ in ["assistant: I fixed the parser"] }) { h in
            try h.store.upsert(SessionInfo(
                id: "s1", name: "demo-s1", projectPath: h.path, status: .idle, lastActivity: h.clock.now, task: "Fix parser"))
            h.http.enqueue(.reply(Responses.text("# Summary\nAll \u{1B}[2Jgood.")))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox) == [])
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.projectStateValue?.busy == false } })
            let messages = recorder.messages
            #expect(messages.first?.projectStateValue?.busy == true)
            let summary = try #require(messages.compactMap(\.summaryValue).first)
            #expect(summary.body == "# Summary\nAll [2Jgood.")
            #expect(summary.headSha == SupervisorFakeGit.sha)
            #expect(messages.compactMap(\.budgetValue).last?.spentUSD ?? 0 > 0)
            let request = try #require(h.http.requests.first).text
            #expect(request.contains("abc1234 2026-11-27 feat: first"))
            #expect(request.contains("Fix parser [idle, claude]"))
            #expect(request.contains("I fixed the parser"))
            #expect(try h.ledgerRows().map(\.status) == ["ok"])
            let state = await h.service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
            #expect(state.first?.projectStateValue?.summary == summary)
        }
    }

    @Test func oneRunPerProject() async throws {
        try await withService(http: FakeHTTP(hold: true)) { h in
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox) == [])
            #expect(await h.service.handle(.requestIdeas(projectPath: h.path), client: nil)
                == [.error("the supervisor is busy with this project")])
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "hi", ideaId: nil), client: nil)
                == [.error("the supervisor is busy with this project")])
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: "/other"), client: nil) == [.error("unknown project")])
            h.http.release(10)
            await h.service.waitForRuns()
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil) == [])
            await h.service.waitForRuns()
        }
    }

    @Test func requestingIdeasDedupes() async throws {
        try await withService { h in
            let existing = try h.idea("Add Tests")
            _ = existing
            h.http.enqueue(.reply(Responses.ideas([
                Responses.idea("add tests!"), Responses.idea("Cache results"), Responses.idea("cache   results"),
            ])))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            #expect(await h.service.handle(.requestIdeas(projectPath: h.path), client: recorder.outbox) == [])
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.projectStateValue?.busy == false } })
            let ideas = recorder.messages.compactMap(\.ideaValue)
            #expect(ideas.map(\.title) == ["Cache results"])
            #expect(ideas.first?.status == .new && ideas.first?.proposedPrompt == "Add tests for the parser")
            #expect(h.http.requests.first?.text.contains("- Add Tests (new)") == true)
        }
    }

    @Test func invalidIdeasAreReported() async throws {
        try await withService { h in
            h.http.enqueue(.reply(Responses.ideas([.string("not an idea"), .object(["title": .string("no rationale")])])))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            _ = await h.service.handle(.requestIdeas(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: the ideas were invalid (none of the 2 ideas had a title and a rationale)" } })
            let row = try #require(try h.ledgerRows().first)
            #expect(row.status == "error")
            #expect(row.error == "the ideas were invalid (none of the 2 ideas had a title and a rationale)")
        }
    }

    @Test func acceptingAndDismissingIdeas() async throws {
        try await withService { h in
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            let idea = try h.idea()
            #expect(await h.service.handle(.acceptIdea(id: idea.id), client: recorder.outbox)
                == [.newSessionDraft(projectPath: h.path, prompt: "Add a cache")])
            #expect(await recorder.waitFor { $0.contains { $0.ideaValue?.status == .accepted } })
            let bare = try h.idea("Just a title", prompt: nil)
            #expect(await h.service.handle(.acceptIdea(id: bare.id), client: nil)
                == [.newSessionDraft(projectPath: h.path, prompt: "Just a title")])
            #expect(await h.service.handle(.acceptIdea(id: UUID()), client: nil) == [.error("unknown idea")])
            #expect(await h.service.handle(.dismissIdea(id: UUID(), reason: nil), client: nil) == [.error("unknown idea")])
            #expect(await h.service.handle(.dismissIdea(id: idea.id, reason: "  not\nnow "), client: nil) == [])
            #expect(await recorder.waitFor { $0.contains { $0.ideaValue?.status == .dismissed } })
            #expect(await h.service.handle(.dismissIdea(id: bare.id, reason: " "), client: nil) == [])
            let all = try SupervisorStore(store: h.store).allIdeas(projectPath: h.path)
            #expect(all.map(\.dismissReason).sorted { ($0 ?? "") < ($1 ?? "") } == [nil, "not now"])
            #expect(await h.service.handle(.acceptIdea(id: idea.id), client: nil) == [.error("the idea was dismissed")])
            let state = await h.service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
            #expect(state.first?.projectStateValue?.ideas.isEmpty == true)
        }
    }

    @Test func threadMessages() async throws {
        try await withService { h in
            let idea = try h.idea()
            h.http.enqueue(.reply(Responses.text("Because caching helps.")))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "Why?", ideaId: idea.id), client: recorder.outbox) == [])
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.compactMap(\.threadValue).count == 2 })
            let thread = recorder.messages.compactMap(\.threadValue)
            #expect(thread.map(\.role) == [.user, .supervisor])
            #expect(thread.map(\.body) == ["Why?", "Because caching helps."])
            #expect(thread.allSatisfy { $0.ideaId == idea.id })
            let request = try #require(h.http.requests.first).text
            #expect(request.contains("the idea under discussion"))
            #expect(request.contains("claude-sonnet-5-5"))
            // A second turn sees the first in the thread.
            h.http.enqueue(.reply(Responses.text("Sure.")))
            _ = await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "Thanks", ideaId: nil), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(h.http.requests.last?.text.contains("supervisor: Because caching helps.") == true)
        }
    }

    @Test func concurrentThreadMessagesStartOneRun() async throws {
        try await withService(http: FakeHTTP(hold: true)) { h in
            async let first = h.service.handle(.sendThreadMessage(projectPath: h.path, text: "one", ideaId: nil), client: nil)
            async let second = h.service.handle(.sendThreadMessage(projectPath: h.path, text: "two", ideaId: nil), client: nil)
            let replies = await [first, second]
            #expect(replies.filter(\.isEmpty).count == 1)
            #expect(replies.contains([.error("the supervisor is busy with this project")]))
            h.http.release(10)
            await h.service.waitForRuns()
        }
    }

    @Test func threadMessageValidation() async throws {
        try await withService { h in
            let other = SupervisorIdea(
                id: UUID(), projectPath: "/other", kind: .idea, title: "T", rationale: "R", proposedPrompt: nil,
                businessLogic: false, status: .new, createdAt: h.clock.now)
            try SupervisorStore(store: h.store).insert(other, runId: UUID())
            let cases: [(String, String, UUID?, String)] = [
                (h.path, " \n", nil, "empty message"),
                (h.path, String(repeating: "x", count: SupervisorService.maxThreadMessageBytes + 1), nil, "message too long"),
                (h.path, "hi\u{202E}", nil, "invalid characters"),
                ("/other", "hi", nil, "unknown project"),
                (h.path, "hi", UUID(), "unknown idea"),
                (h.path, "hi", other.id, "unknown idea"),
            ]
            for (path, text, ideaId, error) in cases {
                #expect(await h.service.handle(.sendThreadMessage(projectPath: path, text: text, ideaId: ideaId), client: nil)
                    == [.error(error)])
            }
            #expect(h.http.requests.isEmpty)
        }
    }

    @Test func budgetRefusals() async throws {
        try await withService(keys: FakeKeys(nil)) { h in
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil) == [.error("no API key stored")])
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "hi", ideaId: nil), client: nil)
                == [.error("no API key stored")])
            #expect(await h.service.budgetSnapshot().state == .notConfigured)
        }
        try await withService(budget: SupervisorBudgetConfig(monthlyCapUSD: 0, billingDay: 1)) { h in
            let budget = await h.service.budgetSnapshot()
            #expect(budget.state == .notConfigured && budget.monthlyCapUSD == 0)
        }
        try await withService(budget: SupervisorBudgetConfig()) { h in
            #expect(await h.service.handle(.requestIdeas(projectPath: h.path), client: nil) == [.error("no billing day set")])
            let budget = await h.service.budgetSnapshot()
            #expect(budget.spentUSD == 0 && budget.periodStart == budget.periodEnd)
        }
        try await withService { h in
            try h.prefill(170)
            #expect(await h.service.budgetSnapshot().state == .limited)
            #expect(await h.service.digest(projectPath: h.path)?.hasPrefix("warning threshold passed") == true)
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil) == [])
            await h.service.waitForRuns()
            try h.prefill(20)
            #expect(await h.service.budgetSnapshot().state == .stopped)
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil).first?.errorText?
                .hasPrefix("hard stop reached") == true)
        }
        try await withService { h in
            #expect(await h.service.digest(projectPath: h.path) == nil)
            await h.service.waitForRuns()
            #expect(h.http.requests.count == 1)
        }
    }

    @Test func concurrentRunsNeverPassTheHardStop() async throws {
        let http = FakeHTTP(hold: true)
        let second = try TempProject(name: "second")
        defer { second.cleanup() }
        let h = try ServiceHarness(http: http, budget: SupervisorBudgetConfig(monthlyCapUSD: 1, billingDay: 1))
        defer { h.cleanup() }
        let service = SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(monthlyCapUSD: 1, billingDay: 1),
            projects: { [h.project.info, second.info] }, timeline: { _ in [] }, runner: h.git, git: .fake, http: http,
            clock: { h.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        // $0.95 hard stop; $0.015 left: room for one summary request (about $0.012 worst case), not two.
        try h.prefill(0.935)
        let first = OutboxRecorder()
        let other = OutboxRecorder()
        defer {
            first.stop()
            other.stop()
        }
        async let a = service.handle(.refreshProjectSummary(projectPath: h.path), client: first.outbox)
        async let b = service.handle(.refreshProjectSummary(projectPath: second.root.path), client: other.outbox)
        let (ra, rb) = await (a, b)
        #expect(ra == [] && rb == [])
        #expect(await eventually { http.requests.count == 1 })
        #expect(await eventually {
            (first.messages + other.messages).contains { $0.errorText != nil }
        })
        http.release(10)
        await service.waitForRuns()
        let errors = (first.messages + other.messages).compactMap(\.errorText)
        #expect(errors == ["supervisor: this request could pass the hard stop of $0.95"])
        #expect(http.requests.count == 1)
        #expect(await service.budgetSnapshot().spentUSD <= 0.95)
    }

    @Test func rejectedKeyStopsUntilTheKeyChanges() async throws {
        try await withService { h in
            h.http.enqueue(.reply(Responses.error(401)))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: API key rejected" } })
            // OLD3: a run's failure names its project.
            let subject = HostErrorSubject(path: h.path)
            #expect(await recorder.waitFor { $0.contains { $0.errorSubject == subject } })
            #expect(await recorder.waitFor { $0.contains { $0.budgetValue?.reason == "API key rejected" } })
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil) == [.error("API key rejected")])
            h.keys.set("sk-ant-new-key")
            #expect(await h.service.budgetSnapshot().state == .active)
            h.keys.set(testKey)
            #expect(await h.service.budgetSnapshot().state == .notConfigured)
        }
        // The key vanishing between the request and the note keeps nothing: the admission,
        // the agent, the reservation and the settlement each read it once.
        try await withService(http: FakeHTTP([.reply(Responses.error(403))]), keys: FakeKeys(testKey, uses: 4)) { h in
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            #expect(h.http.requests.count == 1)
            #expect(await h.service.rejectedKey == nil)
        }
    }

    @Test func rateLimitsBackOff() async throws {
        try await withService { h in
            h.http.enqueue(.reply(Responses.error(429)), .reply(Responses.error(529)))
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
                == [.error("the API is rate limited; try again after 60 s")])
            h.clock.advance(by: 61)
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: the API is rate limited; backing off 120 s" } })
            h.clock.advance(by: 121)
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            #expect(await h.service.backoff == 0)
        }
    }

    @Test func rateLimitMidRunRefusesTheNextRequest() async throws {
        let http = FakeHTTP(hold: true)
        let second = try TempProject(name: "second")
        defer { second.cleanup() }
        let h = try ServiceHarness(http: http)
        defer { h.cleanup() }
        let service = SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { [h.project.info, second.info] }, timeline: { _ in [] }, runner: h.git, git: .fake, http: http,
            clock: { h.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        // The second project's request goes first and is rate limited; then the first
        // project's run, mid tool loop, may not send its next request.
        http.enqueue(.reply(Responses.error(429)), .reply(Responses.toolUse("list_dir", .object(["path": .string(".")]))))
        let first = OutboxRecorder()
        defer { first.stop() }
        _ = await service.handle(.refreshProjectSummary(projectPath: second.root.path), client: nil)
        #expect(await eventually { http.requests.count == 1 })
        _ = await service.handle(.refreshProjectSummary(projectPath: h.path), client: first.outbox)
        #expect(await eventually { http.requests.count == 2 })
        http.release(1)
        #expect(await eventually { await service.backoffUntil != nil })
        http.release(1)
        await service.waitForRuns()
        #expect(await first.waitFor { $0.contains { $0.errorText == "supervisor: the API is rate limited" } })
        #expect(http.requests.count == 2)
    }

    @Test func billingErrorsStopThePeriod() async throws {
        try await withService { h in
            h.http.enqueue(.reply(Responses.error(400, type: "invalid_request_error", message: "Your credit balance is too low")))
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: the API refused for billing: Your credit balance is too low" } })
            let budget = await h.service.budgetSnapshot()
            #expect(budget.state == .stopped && budget.reason == "the API refused: Your credit balance is too low")
            // The next period starts clean.
            h.clock.advance(by: 30 * 86_400)
            #expect(await h.service.budgetSnapshot().state == .active)
            h.http.enqueue(.reply(Responses.error(402)))
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            #expect(await h.service.budgetSnapshot().state == .stopped)
            await h.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1))
            #expect(await h.service.budgetSnapshot().state == .active)
        }
    }

    @Test func reconfiguringMidRun() async throws {
        // Billing error after the billing day was removed: the stop lasts until reconfigured.
        try await withService(http: FakeHTTP([.reply(Responses.error(402))], hold: true)) { h in
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            #expect(await eventually { h.http.requests.count == 1 })
            await h.service.reconfigure(budget: SupervisorBudgetConfig())
            h.http.release()
            await h.service.waitForRuns()
            #expect(await h.service.billingStop?.until == .distantFuture)
        }
        // The next request of a run finds no billing period: refused.
        let replies: [FakeHTTP.Reply] = [.reply(Responses.toolUse("list_dir", .object(["path": .string(".")])))]
        try await withService(http: FakeHTTP(replies, hold: true)) { h in
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            #expect(await eventually { h.http.requests.count == 1 })
            await h.service.reconfigure(budget: SupervisorBudgetConfig())
            h.http.release()
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: no billing day set" } })
        }
    }

    @Test func otherFailuresAreReported() async throws {
        let cases: [(FakeHTTP.Reply, String)] = [
            (.reply(Responses.error(500, message: "boom")), "supervisor: the API refused the request (500): boom"),
            (.fail, "supervisor: the API could not be reached"),
            (.reply(HTTPReply(status: 200, body: Data("[]".utf8))), "supervisor: the API answered unexpectedly: not a Messages API response"),
            (.reply(Responses.message([], stop: "end_turn")), "supervisor: empty answer (end_turn)"),
        ]
        for (reply, expected) in cases {
            try await withService(http: FakeHTTP([reply])) { h in
                let recorder = OutboxRecorder()
                defer { recorder.stop() }
                _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
                await h.service.waitForRuns()
                #expect(await recorder.waitFor { $0.contains { $0.errorText == expected } })
            }
        }
        let cap = Responses.message(
            [.object(["type": .string("tool_use"), "id": .string("t"), "name": .string("list_dir"), "input": .object(["path": .string(".")])])],
            stop: "tool_use", usage: Responses.usage(input: 300_000, output: 0))
        try await withService(http: FakeHTTP([.reply(cap)])) { h in
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: the run reached its own spending cap" } })
        }
        // The key disappears after admission.
        try await withService(keys: FakeKeys(testKey, uses: 1)) { h in
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox) == [])
            await h.service.waitForRuns()
            #expect(h.http.requests.isEmpty)
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: no API key stored" } })
        }
    }

    @Test func unreadableProject() async throws {
        try await withService { h in
            h.project.cleanup()
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: the project cannot be read" } })
        }
    }

    @Test func storeFailures() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("DROP TABLE supervisor_messages")
            #expect(await h.service.handle(.openProject(projectPath: h.path), client: ClientOutbox()) == [.error("store failure")])
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "hi", ideaId: nil), client: nil)
                == [.error("store failure")])
            // A summary run still works; only pushing the state is logged.
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            #expect(h.logs.withLock { $0.contains { $0.hasPrefix("supervisor: cannot read the state") } })
        }
        try await withService { h in
            // Without readable sessions a summary still runs.
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            #expect(try h.ledgerRows().map(\.status) == ["ok"])
        }
        try await withService { h in
            try h.store.rawDatabase.execute("DROP TABLE supervisor_ideas")
            #expect(await h.service.handle(.acceptIdea(id: UUID()), client: nil) == [.error("store failure")])
            #expect(await h.service.handle(.dismissIdea(id: UUID(), reason: nil), client: nil) == [.error("store failure")])
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "hi", ideaId: UUID()), client: nil)
                == [.error("store failure")])
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.requestIdeas(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: store failure" } })
        }
        try await withService { h in
            try h.trigger("no_summary", "BEFORE INSERT ON supervisor_summaries")
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: store failure" } })
        }
        try await withService { h in
            try h.trigger("no_run", "BEFORE INSERT ON supervisor_runs")
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil) == [.error("store failure")])
            try h.store.rawDatabase.execute("DROP TRIGGER no_run")
            try h.trigger("no_message", "BEFORE INSERT ON supervisor_messages")
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "hi", ideaId: nil), client: nil)
                == [.error("store failure")])
        }
        try await withService { h in
            // Settling and finishing fail: both are logged, the run still ends.
            try h.trigger("no_charge", "BEFORE UPDATE ON supervisor_runs WHEN NEW.charged_usd > OLD.charged_usd")
            try h.trigger("no_finish", "BEFORE UPDATE ON supervisor_runs WHEN NEW.status != OLD.status")
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
            await h.service.waitForRuns()
            let logs = h.logs.withLock { $0 }
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot settle a request") })
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot finish run") })
        }
        try await withService { h in
            try h.trigger("no_reserve", "BEFORE UPDATE ON supervisor_runs WHEN NEW.reserved_usd > OLD.reserved_usd")
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: recorder.outbox)
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: store failure" } })
            #expect(h.http.requests.isEmpty)
        }
        try await withService { h in
            try h.store.rawDatabase.execute("ALTER TABLE supervisor_runs RENAME TO gone")
            // An unreadable ledger reads as the whole credit spent.
            #expect(await h.service.budgetSnapshot().state == .stopped)
        }
    }

    @Test func abandonedRunsAreChargedAtStart() async throws {
        let store = try Store(path: ":memory:")
        let ledger = SupervisorStore(store: store)
        let run = SupervisorStore.Run(id: UUID(), projectPath: "/p", kind: .ideas, origin: .onDemand, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try ledger.begin(run)
        _ = try ledger.reserve(0.5, for: run.id, in: DateInterval(start: .distantPast, end: .distantFuture)) { _ in .admit }
        let h = try ServiceHarness(store: store)
        defer { h.cleanup() }
        #expect(await h.service.budgetSnapshot().spentUSD == 0.5)
        #expect(try h.ledgerRows().first?.status == "abandoned")
        let broken = try Store(path: ":memory:")
        try broken.rawDatabase.execute("DROP TABLE supervisor_runs")
        let logged = try ServiceHarness(store: broken)
        defer { logged.cleanup() }
        #expect(logged.logs.withLock { $0.contains { $0.hasPrefix("supervisor: could not settle runs left in flight") } })
    }

    @Test func goneClientsAreForgotten() async throws {
        try await withService { h in
            let (recorder, _) = await h.open()
            let (other, _) = await h.open()
            defer { other.stop() }
            recorder.stop()
            let idea = try h.idea()
            _ = await h.service.handle(.acceptIdea(id: idea.id), client: nil)
            #expect(await h.service.subscriberCount == 1)
            other.stop()
            await h.service.reconfigure(budget: SupervisorBudgetConfig(monthlyCapUSD: 100, billingDay: 1))
            #expect(await h.service.subscriberCount == 0)
            // Unchanged budgets are not sent again.
            let (third, _) = await h.open()
            defer { third.stop() }
            await h.service.reconfigure(budget: SupervisorBudgetConfig(monthlyCapUSD: 100, billingDay: 1))
            #expect(third.messages.compactMap(\.budgetValue).isEmpty)
        }
    }

    @Test func publicInitializer() async throws {
        let service = SupervisorService(
            store: try Store(path: ":memory:"), keys: FakeKeys(nil), budget: SupervisorBudgetConfig(), projects: { nil }, git: .fake)
        #expect(await service.handle(.openProject(projectPath: "/p"), client: ClientOutbox()) == [.error("unknown project")])
        #expect(await service.budgetSnapshot().state == .notConfigured)
        // The default timeline and log: a run whose key vanishes before any request (so no
        // network), on a store whose ledger cannot be settled at start.
        let project = try TempProject()
        defer { project.cleanup() }
        let broken = try Store(path: ":memory:")
        try broken.rawDatabase.execute(
            "CREATE TRIGGER no_abandon BEFORE UPDATE ON supervisor_runs BEGIN SELECT RAISE(ABORT, 'broken'); END")
        try broken.rawDatabase.execute(
            "INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status) VALUES ('r', '/p', 'summary', 'onDemand', 'm', 0, 'running')")
        let defaults = SupervisorService(
            store: broken, keys: FakeKeys(testKey, uses: 1), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { [project.info] }, runner: SupervisorFakeGit(), git: .fake)
        let recorder = OutboxRecorder()
        defer { recorder.stop() }
        #expect(await defaults.handle(.refreshProjectSummary(projectPath: project.root.path), client: recorder.outbox) == [])
        await defaults.waitForRuns()
        #expect(await recorder.waitFor { $0.contains { $0.errorText == "supervisor: no API key stored" } })
    }
}
