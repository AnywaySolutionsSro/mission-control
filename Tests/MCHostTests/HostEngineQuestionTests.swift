import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// W3-ASK: `AskUserQuestion` reaches the user as a question, never the rules, and the
/// user's answer goes back to the hook as an allow with `updatedInput`.
enum QuestionInputs {
    static let restore = JSONValue.object([
        "questions": .array([
            .object([
                "question": .string("Turn the gateway back on?"), "header": .string("Restore"), "multiSelect": .bool(false),
                "options": .array([
                    .object(["label": .string("Turn gateway back on now (Recommended)"), "description": .string("Now")]),
                    .object(["label": .string("Leave it off"), "description": .string("Investigate first")]),
                ]),
            ]),
        ]),
    ])

    static let two = JSONValue.object([
        "questions": .array([
            .object([
                "question": .string("Which colors?"), "header": .string("Colors"), "multiSelect": .bool(true),
                "options": .array([.object(["label": .string("Red")]), .object(["label": .string("Blue")])]),
            ]),
            .object(["question": .string("Why?"), "options": .array([])]),
        ]),
    ])
}

@Suite struct HostEngineQuestionTests {
    func ask(_ h: EngineHarness, _ recorder: StreamRecorder, input: JSONValue = QuestionInputs.restore)
        async throws -> (Task<HookReply, Never>, DecisionRecord, HookEnvelope)
    {
        let envelope = h.permission(tool: "AskUserQuestion", input: input)
        let (task, record) = try await pendingRequest(h, recorder, envelope: envelope)
        return (task, record, envelope)
    }

    @Test func aQuestionWaitsForTheUserWithItsParsedPrompt() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder)
            #expect(record.status == .pending && record.decidedBy == nil)
            #expect(record.headline == "demo · Claude asks: Turn the gateway back on?")
            #expect(record.ruleReason == HostEngine.questionReason(.claude))
            #expect(record.question?.items.first?.options.first?.recommended == true)
            #expect(record.detail.hasPrefix("Restore: Turn the gateway back on?\n  1. Turn gateway back on now"))
            #expect(try h.session()?.status == .waitingOnMe)
            // The push never carries the question's text.
            #expect(await eventually { h.poster.posted == ["demo · a question for you · answer in the app"] })
            #expect(Headline.question(nil, project: "p", agent: .codex) == "p · Codex asks a question")
            #expect(HostEngine.questionReason(.unknown) == "The agent asks you")
            // Stored beside the decision, so a snapshot shows it after a restart.
            #expect(try h.store.pendingDecisions().first?.question == record.question)
            task.cancel()
        }
    }

    @Test func theAnswerGoesBackAsAnAllowWithClaudesInputAndTheAnswers() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, envelope) = try await ask(h, recorder)
            let errors = await h.engine.handle(.answerQuestion(id: record.id, answers: [QuestionAnswer(selected: [0])]))
            #expect(errors.isEmpty)
            let reply = await task.value
            #expect(reply.verdict == .allow)
            #expect(reply.requestId == envelope.requestId)
            let expected = QuestionPrompt.updatedInput(raw: QuestionInputs.restore, answers: [QuestionAnswer(selected: [0])])
            #expect(reply.updatedInput == expected)
            #expect(reply.updatedInput?["answers"] == .object([
                "Turn the gateway back on?": .string("Turn gateway back on now (Recommended)"),
            ]))
            let resolved = try #require(await recorder.waitFor { $0.contains { $0.resolvedDecision != nil } }
                ? recorder.events.compactMap(\.resolvedDecision).first : nil)
            #expect(resolved.status == .allowed && resolved.decidedBy == .user)
            #expect(resolved.question?.answerText(at: 0) == "Turn gateway back on now")

            // A retried hook (the same request) gets the same answer, built from its own input.
            let again = await h.engine.handleHook(envelope)
            #expect(again.verdict == .allow && again.updatedInput == expected)
        }
    }

    @Test func severalQuestionsAreAnsweredAtOnce() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder, input: QuestionInputs.two)
            let answers = [QuestionAnswer(selected: [1, 0]), QuestionAnswer(selected: [], other: "Because")]
            #expect(await h.engine.handle(.answerQuestion(id: record.id, answers: answers)).isEmpty)
            #expect(await task.value.updatedInput?["answers"] == .object([
                "Which colors?": .string("Red, Blue"), "Why?": .string("Because"),
            ]))
        }
    }

    @Test func skippingDeniesWithTheSkippedReason() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder)
            #expect(await h.engine.handle(.answerQuestion(id: record.id, answers: nil)).isEmpty)
            let reply = await task.value
            #expect(reply.verdict == .deny)
            #expect(reply.message == "The user skipped the question")
            #expect(reply.updatedInput == nil)
        }
    }

    @Test func approveNeverAnswersAQuestionButDenySkipsIt() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder)
            #expect(await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil))
                == [.error(HostEngine.answerInAppError)])
            #expect(try h.store.pendingDecisions().map(\.id) == [record.id])
            #expect(await h.engine.handle(.decide(id: record.id, verdict: .deny, message: nil)).isEmpty)
            #expect(await task.value.message == QuestionLimits.skippedReason)

            // A reply (deny with words) reaches Claude as the user wrote it.
            let (second, other, _) = try await ask(h, recorder)
            _ = await h.engine.handle(.decide(id: other.id, verdict: .deny, message: "Ask me later"))
            #expect(await second.value.message == "Ask me later")
        }
    }

    @Test func answersThatDoNotFitOrNameNoQuestionAreRefused() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder)
            #expect(await h.engine.handle(.answerQuestion(id: record.id, answers: [QuestionAnswer(selected: [0, 1])]))
                == [.error(HostEngine.invalidAnswerError)])
            #expect(await h.engine.handle(.answerQuestion(id: UUID(), answers: nil)) == [.error(HostEngine.notAQuestionError)])
            // An ordinary approval is no question.
            let (bash, approval) = try await pendingRequest(h, recorder)
            #expect(await h.engine.handle(.answerQuestion(id: approval.id, answers: [QuestionAnswer(selected: [0])]))
                == [.error(HostEngine.notAQuestionError)])
            #expect(await h.engine.handle(.decide(id: approval.id, verdict: .allow, message: nil)).isEmpty)
            #expect(await bash.value.verdict == .allow)
            #expect(try h.store.pendingDecisions().map(\.id) == [record.id])
            task.cancel()
        }
    }

    /// Rules and modes never decide a question: even read-only-looking input waits.
    @Test func theRulesNeverTouchAQuestion() async throws {
        #expect(RuleEngine(home: HostEngine.noHome).evaluate(
            toolName: "AskUserQuestion", toolInput: QuestionInputs.restore, projectRoot: URL(fileURLWithPath: "/tmp")
        ) == .undecided)
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder, input: .object(["file_path": .string("/tmp/x")]))
            // Input this app cannot show is still a question for the user (answered in the terminal).
            #expect(record.question == nil && record.status == .pending)
            #expect(record.ruleReason == HostEngine.unreadableQuestionReason)
            #expect(record.headline == "demo · Claude asks a question")
            #expect(await h.engine.handle(.answerQuestion(id: record.id, answers: [QuestionAnswer(selected: [0])]))
                == [.error(HostEngine.invalidAnswerError)])
            #expect(await h.engine.handle(.answerQuestion(id: record.id, answers: nil)).isEmpty)
            #expect(await task.value.verdict == .deny)
        }
    }

    @Test func withoutClaudesInputAnAnsweredQuestionGetsNoVerdict() {
        let record = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: UUID().uuidString, toolName: "AskUserQuestion", headline: "h",
            detail: "d", status: .allowed, decidedBy: .user, reason: nil, createdAt: Date(), decidedAt: Date(),
            question: QuestionPrompt.parse(toolInput: QuestionInputs.restore)?.answered([QuestionAnswer(selected: [1])]))
        #expect(HostEngine.reply(for: record).verdict == nil)
        #expect(HostEngine.reply(for: record.with(question: record.question.map { QuestionPrompt(items: $0.items) }),
                                 input: QuestionInputs.restore).verdict == nil)
        #expect(HostEngine.reply(for: record, input: QuestionInputs.restore).verdict == .allow)
    }

    @Test func aHookThatReattachesBringsClaudesInputBack() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (first, record, envelope) = try await ask(h, recorder)
            first.cancel()
            _ = await first.value
            // The same request again (a retry after a dropped connection) waits again.
            let second = Task { await h.engine.handleHook(envelope) }
            #expect(await eventually { await h.engine.waiterCount(for: record.id) == 1 })
            _ = await h.engine.handle(.answerQuestion(id: record.id, answers: [QuestionAnswer(selected: [1])]))
            #expect(await second.value.updatedInput?["answers"] == .object(["Turn the gateway back on?": .string("Leave it off")]))
        }
    }

    @Test func thePhoneNeverAnswersAQuestion() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder)
            let hash = PhoneToken.commandHash(of: record.detail)
            #expect(await h.engine.decideFromPhone(id: record.id, verdict: .deny, commandHash: hash) == .notApprovable)
            #expect(await h.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash) == .notApprovable)
            #expect(try h.store.pendingDecisions().map(\.id) == [record.id])
            task.cancel()
        }
    }

    @Test func aStoreFailureWhileAnsweringIsReported() async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let (task, record, _) = try await ask(h, recorder)
            try h.breakUpdates("decisions")
            #expect(await h.engine.handle(.answerQuestion(id: record.id, answers: [QuestionAnswer(selected: [0])]))
                == [.error("store failure")])
            task.cancel()
        }
    }
}

@Suite struct StoreQuestionTests {
    func pending(_ question: QuestionPrompt?) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: "s", requestId: UUID().uuidString, toolName: "AskUserQuestion", headline: "h",
            detail: "d", status: .pending, decidedBy: nil, reason: nil, createdAt: Date(timeIntervalSince1970: 10),
            decidedAt: nil, question: question)
    }

    @Test func anAnswerIsStoredOnceWithTheDecision() throws {
        let store = try Store(path: ":memory:")
        let prompt = try #require(QuestionPrompt.parse(toolInput: QuestionInputs.restore))
        let record = pending(prompt)
        try store.insert(record)
        let answered = try store.answer(
            id: record.id, question: prompt.answered([QuestionAnswer(selected: [1])]), at: Date(timeIntervalSince1970: 20))
        #expect(answered.status == .allowed && answered.decidedBy == .user)
        #expect(answered.decidedAt == Date(timeIntervalSince1970: 20))
        #expect(answered.question?.answers == [QuestionAnswer(selected: [1])])
        // A second answer changes nothing.
        let again = try store.answer(id: record.id, question: prompt.answered([QuestionAnswer(selected: [0])]), at: Date())
        #expect(again == answered)
        #expect(throws: StoreError.self) { try store.answer(id: UUID(), question: prompt, at: Date()) }
    }

    @Test func aStoredPromptThatNoLongerDecodesReadsAsNone() throws {
        let store = try Store(path: ":memory:")
        let record = pending(nil)
        try store.insert(record)
        try store.rawDatabase.execute(
            "INSERT INTO decision_questions (decision_id, prompt) VALUES (?, 'not json')", [.text(record.id.uuidString)])
        #expect(try store.pendingDecisions().first?.question == nil)
    }

    @Test func pruningForgetsTheQuestionsOfPrunedDecisions() throws {
        let store = try Store(path: ":memory:")
        let prompt = try #require(QuestionPrompt.parse(toolInput: QuestionInputs.restore))
        let old = pending(prompt)
        let kept = pending(prompt)
        try store.insert(old)
        try store.insert(kept)
        _ = try store.answer(id: old.id, question: prompt.answered([QuestionAnswer(selected: [0])]),
                             at: Date(timeIntervalSince1970: 20))
        #expect(try store.pruneDecisions(resolvedBefore: Date(timeIntervalSince1970: 30)) == 1)
        #expect(try store.rawDatabase.query("SELECT decision_id FROM decision_questions") { try $0.text(0) }
            == [kept.id.uuidString])
    }
}
