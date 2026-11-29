import Foundation

/// Whether a card draws the whole of a text its button would send (spec §8.1). A long text
/// is drawn collapsed, its first `collapsedLines` lines cut to `collapsedBytes` UTF-8 bytes
/// on a Character boundary, and the action stays disabled until the user opened it.
///
/// The gate is an allow-list: `allowsAction` is true exactly when `shownText == text`, so a
/// card that draws `shownText` verbatim (never as Markdown) has drawn all of what it sends.
/// A line is ended by any Character that `isNewline` (so `\r\n`, U+2028 and the like count);
/// one trailing line break ends the last line rather than starting a new one.
public struct FullTextGate: Equatable, Sendable {
    public static let collapsedLines = 8, collapsedBytes = 600

    /// The whole text the action would send.
    public let text: String
    /// Its lines, as counted above.
    public let lineCount: Int
    /// More lines or bytes than the collapsed limits.
    public let needsExpanding: Bool
    public private(set) var expanded = false
    /// What a collapsed card draws: a strict prefix of `text` whenever `needsExpanding`.
    private let collapsedText: String

    public init(_ text: String) {
        self.text = text
        lineCount = Self.lines(in: text)
        needsExpanding = lineCount > Self.collapsedLines || text.utf8.count > Self.collapsedBytes
        collapsedText = needsExpanding ? Self.collapse(text) : text
    }

    /// A gate on `text`, opened when the user opened exactly this text. A card keeps the
    /// opened text, not a flag, so a message replaced by another is collapsed again.
    public static func opened(_ text: String, openedText: String?) -> FullTextGate {
        var gate = FullTextGate(text)
        if openedText == text {
            gate.expand()
        }
        return gate
    }

    public var allowsAction: Bool {
        !needsExpanding || expanded
    }

    /// The text an action may send: `text` once it is all drawn, else nil.
    public var approvedText: String? {
        allowsAction ? text : nil
    }

    /// What the card draws now.
    public var shownText: String {
        allowsAction ? text : collapsedText
    }

    /// Lines not drawn, a cut line counted as drawn.
    public var hiddenLines: Int {
        allowsAction ? 0 : lineCount - Self.lines(in: collapsedText)
    }

    public mutating func expand() {
        expanded = true
    }

    static func lines(in text: String) -> Int {
        var breaks = 0
        var endsWithBreak = false
        for character in text {
            endsWithBreak = character.isNewline
            breaks += endsWithBreak ? 1 : 0
        }
        if text.isEmpty {
            return 0
        }
        return endsWithBreak ? breaks : breaks + 1
    }

    /// The first `collapsedLines` lines (without the break that ends the last), cut to
    /// `collapsedBytes` bytes on a Character boundary.
    static func collapse(_ text: String) -> String {
        var bytes = 0
        var lines = 1
        var end = text.startIndex
        for index in text.indices {
            let character = text[index]
            if character.isNewline {
                guard lines < collapsedLines else { break }
                lines += 1
            }
            let size = character.utf8.count
            guard bytes + size <= collapsedBytes else { break }
            bytes += size
            end = text.index(after: index)
        }
        return String(text[..<end])
    }
}
