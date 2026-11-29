import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// An agent's question (`AskUserQuestion`, Codex `requestUserInput`): always the user's to
/// answer, never approved, and a secret answer reaches the agent and nothing else.
@Suite(.timeLimit(.minutes(3))) struct QuestionEngineTests {
    @Test func approveNeverAnswersAQuestion() async throws {
        let rig = try await ApprovalRig(mode: .bypass)
        defer { rig.finish() }
        // Whatever the mode: a question is pending, with the parsed prompt, and nobody's to allow.
        let q = try await rig.ask(Asked.question())
        #expect(q.toolName == QuestionLimits.toolName && q.question == Asked.colors)
        #expect(q.headline == "demo · Claude asks: Which color?")
        #expect(q.ruleReason == "Claude asks you")
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        // The push says a question waits, never its text.
        #expect(await eventually { rig.h.poster.posted == ["demo · a question for you · answer in the app"] })
        #expect(await rig.decide(q, .allow) == rig.refused(q, HostEngine.answerInAppError))
        #expect(try rig.stored(q).status == .pending)
        #expect(rig.stub.calls.answers.isEmpty)
        // The phone neither answers nor skips it.
        let hash = PhoneToken.commandHash(of: q.detail)
        for verdict in [Verdict.allow, .deny] {
            #expect(await rig.engine.decideFromPhone(id: q.id, verdict: verdict, commandHash: hash) == .notApprovable)
        }
        #expect(await rig.engine.heldRequestCount == 1)
    }

    @Test func answersReachTheAgentAndSecretsStayOutOfTheStore() async throws {
        let rig = try await ApprovalRig(agent: .codex)
        defer { rig.finish() }
        let prompt = QuestionPrompt(items: [
            QuestionItem(question: "Which region?", header: "Region", options: [
                QuestionOption(label: "eu", description: nil, recommended: false),
                QuestionOption(label: "us", description: nil, recommended: false),
            ], multiSelect: false, id: "region"),
            QuestionItem(question: "The deploy token?", header: "Token", options: [], multiSelect: false, secret: true, id: "token"),
        ])
        let q = try await rig.ask(Asked.question(prompt))
        #expect(q.ruleReason == "Codex asks you")
        let secret = "  s3cr3t-token-value\u{200B} "
        let given = [QuestionAnswer(selected: [1]), QuestionAnswer(selected: [], other: secret)]
        #expect(await rig.engine.handle(.answerQuestion(id: q.id, answers: given)) == [])
        // The agent's driver gets the answers as typed: it cleans all but the secret.
        #expect(rig.stub.calls.answers == [.answers(given)])
        let stored = try rig.stored(q)
        #expect(stored.status == .allowed && stored.decidedBy == .user)
        #expect(stored.question?.answers == [QuestionAnswer(selected: [1]), QuestionAnswer(selected: [], other: HostEngine.secretPlaceholder)])
        // Nowhere but the agent: not the store, an event, a snapshot or the log.
        let rows = try rig.h.store.rawDatabase.query("SELECT prompt FROM decision_questions") { try $0.text(0) }
        let events = try rig.h.store.events(after: 0).map { String(describing: $0.1) }
        for text in rows + events + rig.lines.all + rig.events.messages.map({ String(describing: $0) }) {
            #expect(!text.contains("s3cr3t"))
        }
        #expect(await rig.events.waitFor { $0.contains(.decisionResolved(stored)) })
        #expect(await rig.h.status(rig.id) == .working)
    }

    @Test func answersThatDoNotFitAreRefusedAndTheQuestionStaysOpen() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let q = try await rig.ask(Asked.question())
        for bad in [[], [QuestionAnswer(selected: [5])], [QuestionAnswer(selected: [0, 1])], [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0])]] {
            #expect(await rig.engine.handle(.answerQuestion(id: q.id, answers: bad)) == rig.refused(q, HostEngine.invalidAnswerError))
        }
        #expect(try rig.stored(q).status == .pending)
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.handle(.answerQuestion(id: q.id, answers: [QuestionAnswer(selected: [0])])) == [])
        #expect(rig.stub.calls.answers == [.answers([QuestionAnswer(selected: [0])])])
        #expect(try rig.stored(q).question?.answerText(at: 0) == "blue")
        // Answered once.
        #expect(await rig.engine.handle(.answerQuestion(id: q.id, answers: [QuestionAnswer(selected: [1])])) == [.error(HostEngine.notAQuestionError)])
        #expect(rig.stub.calls.answers.count == 1)
    }

    @Test func aSkipAndADenyTellTheAgentTheQuestionWasSkipped() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let skipped = try await rig.ask(Asked.question(id: "q1"))
        #expect(await rig.engine.handle(.answerQuestion(id: skipped.id, answers: nil)) == [])
        #expect(try rig.stored(skipped).status == .denied)
        #expect(try rig.stored(skipped).reason == QuestionLimits.skippedReason)
        let denied = try await rig.ask(Asked.question(id: "q2"))
        #expect(await rig.decide(denied, .deny, message: "later") == [])
        #expect(try rig.stored(denied).reason == "later")
        #expect(rig.stub.calls.answers == [.skipQuestion, .skipQuestion])
    }

    @Test func aQuestionTheAppCannotReadCanOnlyBeSkipped() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let q = try await rig.ask(Asked.question(nil))
        #expect(q.question == nil && q.detailTruncated && q.ruleReason == ApprovalBroker.unreadableReason)
        #expect(await rig.engine.handle(.answerQuestion(id: q.id, answers: [QuestionAnswer(selected: [0])]))
            == rig.refused(q, HostEngine.invalidAnswerError))
        #expect(await rig.decide(q, .allow) == rig.refused(q, HostEngine.answerInAppError))
        #expect(await rig.engine.handle(.answerQuestion(id: q.id, answers: nil)) == [])
        #expect(rig.stub.calls.answers == [.skipQuestion])
    }

    @Test func onlyAPendingQuestionIsAnswered() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let tool = try await rig.ask(Asked.tool())
        let answers = [QuestionAnswer(selected: [0])]
        #expect(await rig.engine.handle(.answerQuestion(id: tool.id, answers: answers)) == [.error(HostEngine.notAQuestionError)])
        #expect(await rig.engine.handle(.answerQuestion(id: UUID(), answers: nil)) == [.error(HostEngine.notAQuestionError)])
        #expect(try rig.stored(tool).status == .pending)
        #expect(rig.stub.calls.answers.isEmpty)
    }

    @Test func theRealDriverSendsTheAnswersInsideTheQuestion() async throws {
        let h = try await EngineHarness(scripts: ["claude": .fixture("claude/question")])
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Ask me")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let q = try #require(await h.pendingDecisions().first)
        #expect(q.question?.items.first?.question == "Which color?")
        #expect(await h.engine.handle(.answerQuestion(id: q.id, answers: [QuestionAnswer(selected: [0])])) == [])
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
    }

    // MARK: The store

    @Test func settlingKeepsTheFirstResolutionAndRefusesWhatResolvesNothing() throws {
        let store = try Store(path: ":memory:")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: UUID().uuidString, toolName: QuestionLimits.toolName, headline: "h",
            detail: "d", status: .pending, decidedBy: nil, reason: nil, createdAt: now, decidedAt: nil, question: Asked.colors)
        try store.insert(record)
        for status in [DecisionStatus.pending, .expired] {
            #expect(throws: StoreError.self) {
                try store.settle(id: record.id, as: status, by: .user, reason: nil, answered: nil, at: now)
            }
        }
        #expect(throws: StoreError.self) {
            try store.settle(id: UUID(), as: .allowed, by: .user, reason: nil, answered: nil, at: now)
        }
        let answered = Asked.colors.answered([QuestionAnswer(selected: [1])])
        let first = try store.settle(id: record.id, as: .allowed, by: .phone, reason: "ok", answered: answered, at: now)
        #expect(first.status == .allowed && first.decidedBy == .phone && first.reason == "ok" && first.decidedAt == now)
        #expect(first.question == answered)
        // Resolved rows never change.
        let again = try store.settle(id: record.id, as: .denied, by: .user, reason: "no", answered: Asked.colors, at: now.addingTimeInterval(9))
        #expect(again == first)
        // A denial keeps the question as it was asked.
        let other = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: UUID().uuidString, toolName: QuestionLimits.toolName, headline: "h",
            detail: "d", status: .pending, decidedBy: nil, reason: nil, createdAt: now, decidedAt: nil, question: Asked.colors)
        try store.insert(other)
        let denied = try store.settle(id: other.id, as: .denied, by: .rule("r"), reason: nil, answered: nil, at: now)
        #expect(denied.status == .denied && denied.decidedBy == .rule("r") && denied.question == Asked.colors)
    }

    @Test func prunedDecisionsTakeTheirQuestionsWithThem() throws {
        let store = try Store(path: ":memory:")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: UUID().uuidString, toolName: QuestionLimits.toolName, headline: "h",
            detail: "d", status: .pending, decidedBy: nil, reason: nil, createdAt: now, decidedAt: nil, question: Asked.colors)
        try store.insert(record)
        _ = try store.settle(id: record.id, as: .denied, by: .user, reason: nil, answered: nil, at: now)
        #expect(try store.pruneDecisions(resolvedBefore: now.addingTimeInterval(1)) == 1)
        #expect(try store.rawDatabase.query("SELECT COUNT(*) FROM decision_questions") { $0.int(0) } == [0])
        // A stored prompt that no longer decodes reads as none.
        #expect(Store.decodeQuestion("{") == nil)
    }
}
