import Foundation

/// A question Claude Code asks with its `AskUserQuestion` tool: one to four questions, each
/// with a short header, a few options and possibly several picks. The host reads it from the
/// tool input (`QuestionPrompt.parse`) once, so every string here is already plain and
/// bounded; clients still draw it as untrusted text.
///
/// It rides on `DecisionRecord.question` (optional: an older client sees an ordinary
/// decision) and is answered with `ClientMessage.answerQuestion`, never with `decide`.
public struct QuestionPrompt: Codable, Sendable, Hashable {
    /// The questions, in the order Claude asked them.
    public let items: [QuestionItem]
    /// One answer per item once the user answered; `nil` while pending or when skipped.
    public let answers: [QuestionAnswer]?

    public init(items: [QuestionItem], answers: [QuestionAnswer]? = nil) {
        self.items = items
        self.answers = answers
    }

    /// The same questions with these answers.
    public func answered(_ answers: [QuestionAnswer]) -> QuestionPrompt {
        QuestionPrompt(items: items, answers: answers)
    }

    private enum CodingKeys: String, CodingKey {
        case items, answers
    }

    /// Lenient: answers that do not decode read as none.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([QuestionItem].self, forKey: .items)
        answers = (try? container.decodeIfPresent([QuestionAnswer].self, forKey: .answers)) ?? nil
    }
}

public struct QuestionItem: Codable, Sendable, Hashable {
    /// The question itself, one line.
    public let question: String
    /// The short chip above it ("Restore"); may be empty.
    public let header: String
    public let options: [QuestionOption]
    /// More than one option may be picked.
    public let multiSelect: Bool

    public init(question: String, header: String, options: [QuestionOption], multiSelect: Bool) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }
}

public struct QuestionOption: Codable, Sendable, Hashable {
    /// The label without Claude's "(Recommended)" marker.
    public let label: String
    public let description: String?
    /// Claude marked this option "(Recommended)".
    public let recommended: Bool

    public init(label: String, description: String?, recommended: Bool) {
        self.label = label
        self.description = description
        self.recommended = recommended
    }
}

/// The user's answer to one question: the options picked (indices into its options), and/or
/// their own words ("Other…").
public struct QuestionAnswer: Codable, Sendable, Hashable {
    public let selected: [Int]
    public let other: String?

    public init(selected: [Int], other: String? = nil) {
        self.selected = selected
        self.other = other
    }

    private enum CodingKeys: String, CodingKey {
        case selected, other
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        selected = (try? container.decodeIfPresent([Int].self, forKey: .selected)) ?? []
        other = (try? container.decodeIfPresent(String.self, forKey: .other)) ?? nil
    }
}

/// The bounds every question honours, and the words the hook sends back to Claude.
public enum QuestionLimits {
    public static let toolName = "AskUserQuestion"
    public static let maxQuestions = 4
    public static let maxOptions = 4
    public static let maxHeader = 12
    public static let maxQuestion = 500
    public static let maxLabel = 120
    public static let maxDescription = 300
    /// The user's own answer ("Other…").
    public static let maxOther = 1_000
    /// Claude's marker on the option it suggests.
    public static let recommendedMarker = "(Recommended)"
    /// The deny message when the user skips: Claude carries on without an answer.
    public static let skippedReason = "The user skipped the question"
}
