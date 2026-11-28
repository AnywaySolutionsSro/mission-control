import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W3-ASK: an `AskUserQuestion` call in the transcript becomes the asked question and,
/// once its result arrives, the chosen answer (shape recorded live on Claude Code 2.1.332).
struct ClaudeQuestionParserTests {
    nonisolated(unsafe) static let input: [String: Any] = [
        "questions": [
            [
                "question": "Which color do you prefer?", "header": "Color", "multiSelect": false,
                "options": [["label": "Red", "description": "Choose Red"], ["label": "Blue", "description": "Choose Blue"]],
            ],
            ["question": "Anything else?", "header": "More", "options": [["label": "No"]]],
        ],
    ]

    func result(_ answers: [String: Any]) -> [String: Any] {
        var result = Self.input
        result["answers"] = answers
        return result
    }

    func calls(_ lines: [Substring]) -> [ToolCall] {
        var parser = ClaudeTranscriptParser()
        return lines.flatMap { parser.consume(line: $0) }.compactMap(\.toolCall)
    }

    @Test func theCallCarriesTheQuestionAndThenTheAnswers() throws {
        let calls = calls([
            TranscriptLine.toolUse("toolu_q", name: "AskUserQuestion", input: Self.input),
            TranscriptLine.toolResult(
                "toolu_q", content: "Your questions have been answered",
                toolUseResult: result(["Which color do you prefer?": "Blue", "Anything else?": "Green, my own idea"])),
        ])
        #expect(calls.count == 2)
        let asked = try #require(calls[0].question)
        #expect(calls[0].status == .running)
        #expect(asked.items.map(\.header) == ["Color", "More"])
        #expect(asked.answers == nil)
        let answered = try #require(calls[1].question)
        #expect(answered.answers == [QuestionAnswer(selected: [1]), QuestionAnswer(selected: [], other: "Green, my own idea")])
        #expect(answered.answerText(at: 0) == "Blue")
    }

    @Test func aSkippedQuestionKeepsItsQuestionWithoutAnswers() throws {
        let calls = calls([
            TranscriptLine.toolUse("toolu_q", name: "AskUserQuestion", input: Self.input),
            TranscriptLine.toolResult("toolu_q", content: "The user skipped the question", isError: true),
        ])
        #expect(calls[1].status == .failed)
        #expect(calls[1].question?.answers == nil)
        #expect(calls[1].question?.items.count == 2)
    }

    @Test func oddResultsReadAsUnanswered() throws {
        let prompt = try #require(ClaudeQuestion.prompt(toolName: "AskUserQuestion", input: Self.input))
        #expect(ClaudeQuestion.answered(prompt, toolUseResult: "nope") == prompt)
        #expect(ClaudeQuestion.answered(prompt, toolUseResult: ["questions": [] as [Any]]) == prompt)
        // Fewer questions in the result than asked, an answer that is not text, a blank one.
        let partial = ClaudeQuestion.answered(prompt, toolUseResult: [
            "questions": [["question": "Which color do you prefer?"]],
            "answers": ["Which color do you prefer?": 3],
        ])
        #expect(partial.answers == [QuestionAnswer(selected: []), QuestionAnswer(selected: [])])
        let blank = ClaudeQuestion.answered(prompt, toolUseResult: [
            "questions": [["question": "Which color do you prefer?"]],
            "answers": ["Which color do you prefer?": "\u{200B}"],
        ])
        #expect(blank.answers?.first == QuestionAnswer(selected: []))
    }

    @Test func otherToolsAndUnreadableQuestionsHaveNone() {
        #expect(ClaudeQuestion.prompt(toolName: "Bash", input: Self.input) == nil)
        #expect(ClaudeQuestion.prompt(toolName: "AskUserQuestion", input: ["questions": "x"]) == nil)
        let calls = calls([TranscriptLine.toolUse("toolu_b", name: "Bash", input: ["command": "ls"])])
        #expect(calls.first?.question == nil)
    }
}
