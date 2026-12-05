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
    /// The answer is a secret (Codex `isSecret`): typed into a secure field, passed to the
    /// agent and never stored or logged.
    public let secret: Bool
    /// The agent's id for this question (Codex), which its answer must name. `nil` for Claude.
    public let id: String?

    public init(
        question: String, header: String, options: [QuestionOption], multiSelect: Bool, secret: Bool = false,
        id: String? = nil
    ) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
        self.secret = secret
        self.id = id
    }

    private enum CodingKeys: String, CodingKey {
        case question, header, options, multiSelect, secret, id
    }

    /// A question from a host that predates `secret` and `id` has neither; a malformed one
    /// reads as absent.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        question = try container.decode(String.self, forKey: .question)
        header = try container.decode(String.self, forKey: .header)
        options = try container.decode([QuestionOption].self, forKey: .options)
        multiSelect = try container.decode(Bool.self, forKey: .multiSelect)
        secret = (try? container.decodeIfPresent(Bool.self, forKey: .secret)) ?? false
        id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? nil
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

/// What an MCP server asks the user through the agent (an elicitation): a flat form to fill
/// in, or a page to open. It rides on `DecisionRecord.form`; the answer is `ClientMessage.decide`
/// with `form`. Every string is the server's: bounded and cleaned by the host, drawn as untrusted.
public struct FormPrompt: Codable, Sendable, Hashable {
    public let message: String
    public let fields: [FormField]
    /// The page to open instead of (or before) filling in fields; shown, never opened unasked.
    public let url: String?

    public init(message: String, fields: [FormField], url: String?) {
        self.message = message
        self.fields = fields
        self.url = url
    }

    /// False when a required field is of a kind this version cannot show: the user could
    /// not fill it in, so the form can only be declined. An optional one is left out.
    public var canBeAccepted: Bool {
        !fields.contains { $0.required && $0.kind == .unknown }
    }
}

public struct FormField: Codable, Sendable, Hashable {
    public enum Kind: Codable, Sendable, Hashable {
        case text, number, boolean, choice([String])
        /// A kind from a newer host: the field is shown as unsupported and never filled in.
        case unknown

        /// The synthesized shape, read by hand, so that a kind this version cannot read is
        /// `.unknown` and the rest of the form still arrives. Only a value that is not an
        /// object is refused.
        public init(from decoder: any Decoder) throws {
            switch try WireCase.name(in: decoder) {
            case "text": self = .text
            case "number": self = .number
            case "boolean": self = .boolean
            case "choice":
                let options = try? WireCase.fields(of: "choice", in: decoder).decode([String].self, forKey: WireKey.value)
                self = options.map(Kind.choice) ?? .unknown
            default: self = .unknown
            }
        }
    }

    /// The name the answer is sent under (`decide`'s `form` key).
    public let key: String
    public let label: String
    public let kind: Kind
    public let required: Bool

    public init(key: String, label: String, kind: Kind, required: Bool) {
        self.key = key
        self.label = label
        self.kind = kind
        self.required = required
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
