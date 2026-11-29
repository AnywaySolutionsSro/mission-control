import Foundation

/// The `@word` being typed at the caret, which opens the mention picker (spec §8a.3): an `@`
/// at the start of the text or right after whitespace, then no whitespace up to the caret.
/// A later `@` is part of the word (`@node_modules/@scope/x`). `a@b.c` (an address) and
/// `(@x` are not mentions.
public enum MentionQuery {
    /// The longest word after the `@`, in UTF-8 bytes. A longer word is not a mention being
    /// typed, and no keystroke scans further than this.
    public static let maxWordBytes = 256

    /// `caret` is a UTF-16 offset, as the text view reports it. `range` runs from the `@` to
    /// the end of the word the caret is in, so accepting replaces the whole word; `query` is
    /// the text between the `@` and the caret. Nil when the caret is outside the text or
    /// inside a character, or the caret is not in an `@word` at a word start.
    public static func active(in text: String, caret: Int) -> (range: Range<String.Index>, query: String)? {
        guard let index = characterIndex(in: text, utf16Offset: caret), let at = mentionStart(in: text, before: index)
        else { return nil }
        let query = text[text.index(after: at)..<index]
        guard let end = wordEnd(in: text, from: index, budget: maxWordBytes - query.utf8.count) else { return nil }
        return (at..<end, String(query))
    }

    /// The Character boundary `offset` UTF-16 units into `text`; nil when there is none.
    static func characterIndex(in text: String, utf16Offset offset: Int) -> String.Index? {
        let utf16 = text.utf16
        guard offset >= 0, let index = utf16.index(utf16.startIndex, offsetBy: offset, limitedBy: utf16.endIndex)
        else { return nil }
        return index.samePosition(in: text)
    }

    /// The `@` that starts the word ending at `index`: the first `@` back from it that is at a
    /// word start (one inside the word is part of it).
    private static func mentionStart(in text: String, before index: String.Index) -> String.Index? {
        var cursor = index
        var bytes = 0
        while cursor > text.startIndex {
            let previous = text.index(before: cursor)
            let character = text[previous]
            if character == "@", previous == text.startIndex || text[text.index(before: previous)].isWhitespace {
                return previous
            }
            bytes += character.utf8.count
            guard !character.isWhitespace, bytes <= maxWordBytes else { return nil }
            cursor = previous
        }
        return nil
    }

    /// Where the word at `index` ends: the next whitespace or the end of the text; nil when
    /// the rest of the word is longer than `budget` bytes.
    private static func wordEnd(in text: String, from index: String.Index, budget: Int) -> String.Index? {
        var cursor = index
        var bytes = 0
        while cursor < text.endIndex, !text[cursor].isWhitespace {
            bytes += text[cursor].utf8.count
            guard bytes <= budget else { return nil }
            cursor = text.index(after: cursor)
        }
        return cursor
    }
}
