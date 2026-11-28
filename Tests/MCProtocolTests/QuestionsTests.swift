import Foundation
import Testing
@testable import MCProtocol

/// W3-ASK: Claude's `AskUserQuestion` input read leniently and bounded, answers checked,
/// and written back in the shape Claude Code reads.
enum QuestionFixtures {
    static func option(_ label: String, _ description: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["label": .string(label)]
        if let description { fields["description"] = .string(description) }
        return .object(fields)
    }

    static func question(
        _ text: String, header: String? = "Restore", options: [JSONValue], multiSelect: JSONValue? = .bool(false)
    ) -> JSONValue {
        var fields: [String: JSONValue] = ["question": .string(text), "options": .array(options)]
        if let header { fields["header"] = .string(header) }
        if let multiSelect { fields["multiSelect"] = multiSelect }
        return .object(fields)
    }

    /// The live bug's input: one question, the first option recommended.
    static let restore = JSONValue.object([
        "questions": .array([
            question(
                "Turn the gateway back on?",
                options: [
                    option("Turn gateway back on now (Recommended)", "Restores traffic at once"),
                    option("Leave it off", "Investigate first"),
                ]),
        ]),
    ])

    static let colorsAndSizes = JSONValue.object([
        "questions": .array([
            question("Which colors?", header: "Colors", options: [option("Red"), option("Blue"), option("Green")],
                     multiSelect: .bool(true)),
            question("Which size?", header: "Size", options: [option("S"), option("M")]),
        ]),
        "extra": .string("kept"),
    ])
}

struct QuestionParseTests {
    @Test func theLiveBugsQuestionParses() throws {
        let prompt = try #require(QuestionPrompt.parse(toolInput: QuestionFixtures.restore))
        #expect(prompt.items.count == 1)
        let item = prompt.items[0]
        #expect(item.header == "Restore")
        #expect(item.question == "Turn the gateway back on?")
        #expect(item.multiSelect == false)
        #expect(item.options == [
            QuestionOption(label: "Turn gateway back on now", description: "Restores traffic at once", recommended: true),
            QuestionOption(label: "Leave it off", description: "Investigate first", recommended: false),
        ])
        #expect(prompt.answers == nil)
    }

    @Test func missingFieldsDefault() throws {
        let input = JSONValue.object(["questions": .array([
            .object(["question": .string("Go?"), "multiSelect": .string("yes")]),
        ])])
        let item = try #require(QuestionPrompt.parse(toolInput: input)?.items.first)
        #expect(item.header == "")
        #expect(item.options.isEmpty)
        #expect(item.multiSelect == false)
    }

    @Test(arguments: [
        JSONValue.null,
        .object([:]),
        .object(["questions": .array([])]),
        .object(["questions": .string("nope")]),
        .object(["questions": .array([.object(["header": .string("x")])])]),
        .object(["questions": .array([.object(["question": .string("  \u{0007} ")])])]),
        .object(["questions": .array([QuestionFixtures.question("Q?", options: [.object(["description": .string("no label")])])])]),
        .object(["questions": .array([QuestionFixtures.question("Q?", options: [QuestionFixtures.option("\u{202E}")])])]),
    ])
    func unusableInputIsNoQuestion(_ input: JSONValue) {
        #expect(QuestionPrompt.parse(toolInput: input) == nil)
    }

    @Test func pastFourQuestionsAndOptionsTheRestIsDropped() throws {
        let options = (1...6).map { QuestionFixtures.option("o\($0)") }
        let questions = (1...6).map { QuestionFixtures.question("q\($0)?", options: options) }
        let prompt = try #require(QuestionPrompt.parse(toolInput: .object(["questions": .array(questions)])))
        #expect(prompt.items.map(\.question) == ["q1?", "q2?", "q3?", "q4?"])
        #expect(prompt.items.allSatisfy { $0.options.map(\.label) == ["o1", "o2", "o3", "o4"] })
    }

    @Test func hostileAndOversizedTextIsPlainAndBounded() throws {
        let long = String(repeating: "x", count: 5_000)
        let input = JSONValue.object(["questions": .array([
            QuestionFixtures.question(
                "Delete\u{1B}[31m everything?\n\u{202E}now" + long, header: "A very long header indeed",
                options: [QuestionFixtures.option("Yes\u{0000}\u{200B}" + long, "line\nbreak" + long)]),
        ])])
        let item = try #require(QuestionPrompt.parse(toolInput: input)?.items.first)
        #expect(item.header.count <= QuestionLimits.maxHeader)
        #expect(item.question.count <= QuestionLimits.maxQuestion)
        #expect(item.question.hasPrefix("Delete everything? now"))
        #expect(!item.question.unicodeScalars.contains { $0.value < 0x20 || $0 == "\u{202E}" })
        #expect(item.options[0].label.count <= QuestionLimits.maxLabel)
        #expect(item.options[0].label.hasPrefix("Yesx"))
        #expect(try #require(item.options[0].description).count <= QuestionLimits.maxDescription)
        #expect(item.options[0].description?.contains("\n") == false)
    }

    @Test func theRecommendedMarkerCountsOnlyAtTheEnd() {
        #expect(QuestionPrompt.splitRecommended("Go (recommended)") == ("Go", true))
        #expect(QuestionPrompt.splitRecommended("(Recommended) go") == ("(Recommended) go", false))
        #expect(QuestionPrompt.splitRecommended("(Recommended)") == ("(Recommended)", false))
    }

    @Test func aBlankDescriptionReadsAsNone() throws {
        let input = JSONValue.object(["questions": .array([
            QuestionFixtures.question("Q?", options: [QuestionFixtures.option("A", " \u{200B} ")]),
        ])])
        #expect(try #require(QuestionPrompt.parse(toolInput: input)).items[0].options[0].description == nil)
    }
}

struct QuestionAnswerTests {
    let prompt = QuestionPrompt.parse(toolInput: QuestionFixtures.colorsAndSizes)!

    @Test func fittingAnswersAreTidied() {
        let answers = [QuestionAnswer(selected: [2, 0], other: "  teal\u{0007} "), QuestionAnswer(selected: [1])]
        #expect(prompt.validated(answers) == [QuestionAnswer(selected: [0, 2], other: "teal"), QuestionAnswer(selected: [1])])
        // Typed text alone answers a single-choice question; blank text is none.
        #expect(prompt.validated([QuestionAnswer(selected: [1], other: " "), QuestionAnswer(selected: [], other: "XL")])
            == [QuestionAnswer(selected: [1]), QuestionAnswer(selected: [], other: "XL")])
    }

    @Test(arguments: [
        [QuestionAnswer(selected: [0])],
        [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0])],
        [QuestionAnswer(selected: [3]), QuestionAnswer(selected: [0])],
        [QuestionAnswer(selected: [-1]), QuestionAnswer(selected: [0])],
        [QuestionAnswer(selected: [1, 1]), QuestionAnswer(selected: [0])],
        [QuestionAnswer(selected: []), QuestionAnswer(selected: [0])],
        [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0, 1])],
        [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0], other: "and this")],
        [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [])],
        [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [], other: String(repeating: "y", count: 4_001))],
    ])
    func answersThatDoNotFitAreRefused(_ answers: [QuestionAnswer]) {
        #expect(prompt.validated(answers) == nil)
    }

    @Test func longTypedTextIsCutToTheCap() throws {
        let typed = String(repeating: "y", count: 3_000)
        let tidy = try #require(prompt.validated([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [], other: typed)]))
        #expect(try #require(tidy[1].other).count == QuestionLimits.maxOther)
    }

    @Test func answerTextJoinsLabelsAndTypedText() {
        let answered = prompt.answered([QuestionAnswer(selected: [0, 1], other: "teal"), QuestionAnswer(selected: [1])])
        #expect(answered.answerText(at: 0) == "Red, Blue, teal")
        #expect(answered.answerText(at: 1) == "M")
        #expect(answered.answerText(at: 2) == nil)
        #expect(prompt.answerText(at: 0) == nil)
        // Picks that name no option, or nothing at all, are no answer.
        let odd = prompt.answered([QuestionAnswer(selected: [9]), QuestionAnswer(selected: [])])
        #expect(odd.answerText(at: 0) == nil)
        #expect(odd.answerText(at: 1) == nil)
    }

    @Test func theUpdatedInputEchoesClaudesInputAndAddsTheAnswers() throws {
        let answers = [QuestionAnswer(selected: [0, 2], other: "teal"), QuestionAnswer(selected: [1])]
        let updated = try #require(QuestionPrompt.updatedInput(raw: QuestionFixtures.colorsAndSizes, answers: answers))
        guard case .object(var fields) = updated, case .object(let originals) = QuestionFixtures.colorsAndSizes else {
            Issue.record("not an object")
            return
        }
        #expect(fields.removeValue(forKey: "answers") == .object([
            "Which colors?": .string("Red, Green, teal"), "Which size?": .string("M"),
        ]))
        #expect(fields == originals)
    }

    @Test func theRecommendedLabelGoesBackAsClaudeWroteIt() throws {
        let updated = try #require(QuestionPrompt.updatedInput(
            raw: QuestionFixtures.restore, answers: [QuestionAnswer(selected: [0])]))
        #expect(updated["answers"] == .object(["Turn the gateway back on?": .string("Turn gateway back on now (Recommended)")]))
    }

    @Test func typedTextAnswersAQuestionWithoutOptions() {
        let raw = JSONValue.object(["questions": .array([.object(["question": .string("Why?")])])])
        let updated = QuestionPrompt.updatedInput(raw: raw, answers: [QuestionAnswer(selected: [], other: "Because")])
        #expect(updated?["answers"] == .object(["Why?": .string("Because")]))
    }

    @Test(arguments: [
        (JSONValue.string("x"), [QuestionAnswer(selected: [0])]),
        (QuestionFixtures.restore, []),
        (QuestionFixtures.restore, [QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0])]),
        (QuestionFixtures.restore, [QuestionAnswer(selected: [5])]),
        (QuestionFixtures.restore, [QuestionAnswer(selected: [])]),
        (JSONValue.object(["questions": .array([.object(["options": .array([])])])]), [QuestionAnswer(selected: [], other: "x")]),
        (JSONValue.object(["questions": .array([QuestionFixtures.question("Q?", options: [.object([:])])])]),
         [QuestionAnswer(selected: [0])]),
    ])
    func noUpdatedInputWhenTheRawInputNoLongerMatches(_ raw: JSONValue, _ answers: [QuestionAnswer]) {
        #expect(QuestionPrompt.updatedInput(raw: raw, answers: answers) == nil)
    }

    @Test func plainTextNumbersTheOptions() throws {
        let restore = try #require(QuestionPrompt.parse(toolInput: QuestionFixtures.restore))
        #expect(restore.plainText == """
            Restore: Turn the gateway back on?
              1. Turn gateway back on now (Recommended) — Restores traffic at once
              2. Leave it off — Investigate first
            """)
        let bare = QuestionPrompt(items: [QuestionItem(question: "Why?", header: "", options: [], multiSelect: false)])
        #expect(bare.plainText == "Why?")
    }
}

struct QuestionWireTests {
    let prompt = QuestionPrompt.parse(toolInput: QuestionFixtures.restore)!

    func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func aDecisionCarriesItsQuestion() throws {
        let record = Fixtures.decision.with(question: prompt.answered([QuestionAnswer(selected: [1])]))
        #expect(try roundTrip(record) == record)
        #expect(record.with(question: nil).question == nil)
        #expect(record.with(question: nil).id == record.id)
    }

    @Test func aQuestionThatDoesNotDecodeReadsAsNone() throws {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Fixtures.decision)) as! [String: Any]
        object["question"] = ["items": "nope"]
        let decoded = try JSONDecoder().decode(DecisionRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.question == nil)
        // Malformed answers are dropped, the questions kept.
        let lenient = try JSONDecoder().decode(QuestionPrompt.self, from: Data(#"""
            {"items":[{"question":"Q","header":"","options":[],"multiSelect":false}],"answers":"x"}
            """#.utf8))
        #expect(lenient.items.count == 1 && lenient.answers == nil)
        let answer = try JSONDecoder().decode(QuestionAnswer.self, from: Data(#"{"selected":"x","other":3}"#.utf8))
        #expect(answer == QuestionAnswer(selected: []))
    }

    @Test func answerQuestionRoundTrips() throws {
        let id = UUID()
        for message in [ClientMessage.answerQuestion(id: id, answers: [QuestionAnswer(selected: [0], other: "x")]),
                        .answerQuestion(id: id, answers: nil)] {
            #expect(try roundTrip(message) == message)
        }
    }

    @Test func aReplyCarriesTheUpdatedInput() throws {
        let reply = HookReply(verdict: .allow, message: nil, requestId: UUID(), updatedInput: .object(["a": .bool(true)]))
        let decoded = try JSONDecoder().decode(HookReply.self, from: JSONEncoder().encode(reply))
        #expect(decoded.updatedInput == reply.updatedInput)
        // An older host's reply has none.
        let old = try JSONDecoder().decode(HookReply.self, from: Data(#"{"verdict":"allow"}"#.utf8))
        #expect(old.updatedInput == nil)
    }

    @Test func aToolCallCarriesItsQuestionAndOlderOnesDecode() throws {
        let call = ToolCall(toolUseId: "t", name: "AskUserQuestion", summary: "s", status: .running, question: prompt)
        let decoded = try JSONDecoder().decode(ToolCall.self, from: JSONEncoder().encode(call))
        #expect(decoded.question == prompt)
        let old = try JSONDecoder().decode(ToolCall.self, from: Data(#"""
            {"toolUseId":"t","name":"Bash","summary":"ls","status":"succeeded","question":{"items":1}}
            """#.utf8))
        #expect(old.question == nil && old.detail == nil && old.durationMs == nil)
    }
}
