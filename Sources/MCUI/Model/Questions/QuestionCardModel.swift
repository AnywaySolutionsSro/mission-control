import Foundation
import MCProtocol

/// A question Claude asks (`AskUserQuestion`), sanitized once so views only format: the
/// pending card's sections and options, and in the conversation each answer given.
public struct QuestionCardModel: Equatable, Hashable, Sendable {
    public struct Option: Equatable, Hashable, Sendable {
        public let label: String
        public let description: String?
        public let recommended: Bool
    }

    public struct Section: Equatable, Hashable, Sendable {
        /// The chip above the question; empty when Claude gave none.
        public let header: String
        public let question: String
        public let options: [Option]
        public let multiSelect: Bool
        /// What the user answered (labels and typed text, comma separated), when answered.
        /// A secret's answer is never shown: it reads `secretAnswer`.
        public let answer: String?
        /// The answer is a secret (Codex `isSecret`): typed into a secure field, never shown.
        public let secret: Bool
    }

    /// What the conversation shows for an answered secret.
    public static let secretAnswer = "Answered (hidden)"

    public let sections: [Section]

    public init(_ prompt: QuestionPrompt) {
        sections = prompt.items.enumerated().map { index, item in
            Section(
                header: CardText.plain(item.header, maxLength: QuestionLimits.maxHeader),
                question: CardText.plain(item.question, maxLength: QuestionLimits.maxQuestion),
                options: item.options.prefix(QuestionLimits.maxOptions).map { option in
                    Option(
                        label: CardText.plain(option.label, maxLength: QuestionLimits.maxLabel),
                        description: option.description.map { CardText.plain($0, maxLength: QuestionLimits.maxDescription) },
                        recommended: option.recommended)
                },
                multiSelect: item.multiSelect,
                answer: prompt.answerText(at: index).map { answer in
                    item.secret ? Self.secretAnswer : CardText.plain(answer, maxLength: QuestionLimits.maxOther)
                },
                secret: item.secret
            )
        }
    }

    /// One question whose options answer it with a single click (no Submit needed).
    public var answersOnClick: Bool {
        sections.count == 1 && !sections[0].multiSelect
    }

    /// The card's title: the first question.
    public var title: String {
        sections.first?.question ?? ""
    }
}

/// What the user has picked and typed on a pending question card, per section.
///
/// Typed text may be a secret: the draft's description and mirror (what `dump`, string
/// interpolation and the debugger show) never include it, only whether something was typed.
public struct QuestionDraft: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    /// The option indices picked in each section.
    public internal(set) var picks: [Set<Int>]
    /// The "Other…" text of each section.
    public internal(set) var other: [String]
    /// The section the number keys pick in.
    public internal(set) var active: Int

    init(sections: Int) {
        picks = Array(repeating: [], count: sections)
        other = Array(repeating: "", count: sections)
        active = 0
    }

    /// The answers to send, one per section (typed text trimmed; blank reads as none).
    var answers: [QuestionAnswer] {
        zip(picks, other).map { picks, text in
            let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return QuestionAnswer(selected: picks.sorted(), other: typed.isEmpty ? nil : typed)
        }
    }

    /// Whether each section has typed text, never the text.
    private var typed: [String] {
        other.map { $0.isEmpty ? "empty" : "typed" }
    }

    public var description: String {
        "QuestionDraft(picks: \(picks.map { $0.sorted() }), other: \(typed), active: \(active))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["picks": picks, "other": typed, "active": active], displayStyle: .struct)
    }
}
