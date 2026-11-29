import Foundation
import MCProtocol

/// The small argument sheet of a palette row that needs one (review target, a folder to
/// add, a goal), and the checks its text passes before a command is built. A typed
/// `/review main` goes through the same checks (`CommandPalette.nativeAction`).
public enum CommandArgument {
    /// What a review looks at, as the sheet offers it.
    public enum ReviewChoice: String, CaseIterable, Sendable {
        case uncommitted, baseBranch, commit, custom

        public var label: String {
            switch self {
            case .uncommitted: "Uncommitted"
            case .baseBranch: "Branch"
            case .commit: "Commit"
            case .custom: "Instructions"
            }
        }
    }

    /// The longest argument, in UTF-8 bytes.
    public static let maxBytes = 1_024

    /// The command for `name` with `text`, or nil when the text does not pass:
    /// - every text is trimmed, one line, at most `maxBytes`, without control or format
    ///   characters (except the emoji joiner);
    /// - a folder is an absolute path without a `..` component;
    /// - a branch or commit is one word that does not start with `-`;
    /// - only a review of uncommitted changes takes no text.
    public static func command(_ name: SessionCommand.Name, text: String, review: ReviewChoice = .custom) -> SessionCommand? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == .review, review == .uncommitted { return .review(.uncommitted) }
        guard isPlainLine(value) else { return nil }
        switch name {
        case .review: return reviewTarget(review, value).map { .review($0) }
        case .addDirectory: return isFolder(value) ? .addDirectory(path: value) : nil
        case .goal: return .goal(value)
        default: return nil
        }
    }

    public static func title(for name: SessionCommand.Name) -> String {
        switch name {
        case .review: "Review"
        case .addDirectory: "Add a folder"
        case .goal: "Set the goal"
        default: "Command"
        }
    }

    /// The field's placeholder; empty when the choice takes no text.
    public static func prompt(for name: SessionCommand.Name, review: ReviewChoice) -> String {
        switch (name, review) {
        case (.review, .uncommitted): ""
        case (.review, .baseBranch): "Base branch"
        case (.review, .commit): "Commit"
        case (.review, _): "What to look at"
        case (.addDirectory, _): "Absolute path of the folder"
        default: "The goal"
        }
    }

    static func reviewTarget(_ choice: ReviewChoice, _ value: String) -> ReviewTarget? {
        switch choice {
        case .baseBranch: isWord(value) ? .baseBranch(value) : nil
        case .commit: isWord(value) ? .commit(value) : nil
        case .custom, .uncommitted: .custom(value)
        }
    }

    static func isPlainLine(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maxBytes else { return false }
        // Format characters hide or reorder text (bidi overrides); only the joiner of emoji
        // sequences is kept.
        return !value.unicodeScalars.contains { scalar in
            let category = scalar.properties.generalCategory
            return category == .control || (category == .format && scalar != "\u{200D}")
        }
    }

    static func isWord(_ value: String) -> Bool {
        !value.hasPrefix("-") && !value.contains(where: \.isWhitespace)
    }

    static func isFolder(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.split(separator: "/").contains("..")
    }
}
