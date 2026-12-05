import Foundation
import MCProtocol

/// An `AskUserQuestion` call in the transcript: the question from its input, and the answers
/// from its result's `toolUseResult` (`{questions, answers}`, answers keyed by the original
/// question text, multiple picks comma-joined).
enum ClaudeQuestion {
    /// The parsed question of an `AskUserQuestion` input; nil for any other tool.
    static func prompt(toolName: String, input: ClaudeJSON.Object) -> QuestionPrompt? {
        guard toolName == QuestionLimits.toolName, let value = jsonValue(input) else { return nil }
        return QuestionPrompt.parse(toolInput: value)
    }

    /// `prompt` with the answers the result recorded. An answer that is exactly one of the
    /// original labels reads as that option; anything else (several picks, typed text) as
    /// typed text. A question without an answer reads as unanswered.
    static func answered(_ prompt: QuestionPrompt, toolUseResult: Any?) -> QuestionPrompt {
        guard let result = toolUseResult as? ClaudeJSON.Object,
              let questions = result["questions"] as? [Any],
              let answers = result["answers"] as? ClaudeJSON.Object
        else { return prompt }
        let found = prompt.items.indices.map { index -> QuestionAnswer in
            let raw = index < questions.count ? questions[index] as? ClaudeJSON.Object : nil
            guard let text = raw?["question"] as? String, let value = answers[text] as? String else {
                return QuestionAnswer(selected: [])
            }
            let labels = (raw?["options"] as? [Any])?.map { ($0 as? ClaudeJSON.Object)?["label"] as? String } ?? []
            if let pick = labels.prefix(prompt.items[index].options.count).firstIndex(of: value) {
                return QuestionAnswer(selected: [pick])
            }
            let typed = TextSanitizer.plain(value, maxLength: QuestionLimits.maxOther)
            return QuestionAnswer(selected: [], other: typed.isEmpty ? nil : typed)
        }
        return prompt.answered(found)
    }

    /// Transcript JSON (already parsed by `JSONSerialization`) as a `JSONValue`.
    private static func jsonValue(_ object: ClaudeJSON.Object) -> JSONValue? {
        (try? JSONSerialization.data(withJSONObject: object)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}
