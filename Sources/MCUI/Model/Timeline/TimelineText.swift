import Foundation

/// How transcript text becomes row text.
enum TimelineText {
    /// A user message: each line sanitized as plain text (escape sequences and hidden
    /// scalars dropped), line breaks kept, at most `Limits.userText` Characters in all.
    static func user(_ text: String) -> String {
        var budget = TimelineStore.Limits.userText
        var lines: [String] = []
        for line in bounded(text, TimelineStore.Limits.userText).split(
            omittingEmptySubsequences: false, whereSeparator: \.isNewline
        ) {
            guard budget > 0 else { break }
            let clean = CardText.plain(String(line), maxLength: budget)
            lines.append(clean)
            budget -= clean.count + 1
        }
        return lines.joined(separator: "\n")
    }

    /// Assistant Markdown source, only bounded here: the Markdown renderer sanitizes it
    /// (and neutralizes links and images) before anything is drawn.
    static func assistant(_ text: String) -> String {
        bounded(text, TimelineStore.Limits.assistantText)
    }

    /// At most `limit` scalars, read without scanning the rest of a huge string.
    static func bounded(_ text: String, _ limit: Int) -> String {
        // A scalar takes at least one UTF-8 byte, so this many bytes cannot be too long.
        guard text.utf8.count > limit else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.prefix(limit))
        return String(scalars)
    }
}
