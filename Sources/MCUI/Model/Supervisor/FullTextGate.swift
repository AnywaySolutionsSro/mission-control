import Foundation

/// Whether a card draws the whole of a text its button would send (spec §8.1). A long text
/// is drawn collapsed, its first `collapsedLines` lines cut to `collapsedBytes` UTF-8 bytes
/// on a Character boundary, and the action stays disabled until the user opened it.
///
/// The gate is an allow-list. `allowsAction` needs both:
/// - `isOpen`, which is true exactly when `shownText` is all of `text` (compared as UTF-8),
///   so a card that draws `shownText` verbatim (never as Markdown) has drawn all it sends;
/// - `intact`: no sanitizer limit changed the text (`SanitizedText.capped`, from the pass
///   that made it). Such a text is shown, but never sent;
/// - `fitsLayout`: CoreText lays the whole text out with the card's font at the narrowest
///   card width, no line wider than it and no ink over a neighbouring line, within its
///   time budget (`CardTextLayout`, measured off the main thread by `CardLayoutStore`).
///   The layout, not a text rule, decides. While it is measured the card says "Checking…";
///   a text that does not fit, or is too slow to lay out, is shown, but never sent.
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
    /// No sanitizer limit changed the text (see above); false refuses the action.
    public let intact: Bool
    /// What the layout check says (see above); only `.fits` allows the action.
    public let layout: LayoutVerdict
    /// What a collapsed card draws: a strict prefix of `text` whenever `needsExpanding`.
    private let collapsedText: String

    /// A gate whose layout verdict comes from `CardLayoutStore.shared` (measured off the
    /// main thread when it is not known yet: `.pending` until then). A text that is not
    /// intact is never measured.
    @MainActor
    public init(_ text: String, intact: Bool) {
        self.init(text, intact: intact, layout: intact ? CardLayoutStore.shared.verdict(for: text) : .overflows)
    }

    public init(_ text: String, intact: Bool, layout: LayoutVerdict) {
        self.text = text
        self.intact = intact
        self.layout = layout
        lineCount = Self.lines(in: text)
        needsExpanding = lineCount > Self.collapsedLines || text.utf8.count > Self.collapsedBytes
        collapsedText = needsExpanding ? Self.collapse(text) : text
    }

    /// A gate on `text`, opened when the user opened exactly this text. A card keeps the
    /// opened text, not a flag, so a message replaced by another is collapsed again.
    @MainActor
    public static func opened(_ text: String, openedText: String?, intact: Bool) -> FullTextGate {
        var gate = FullTextGate(text, intact: intact)
        if openedText?.utf8.elementsEqual(text.utf8) == true {
            gate.expand()
        }
        return gate
    }

    /// All of `text` is drawn.
    public var isOpen: Bool {
        !needsExpanding || expanded
    }

    public var fitsLayout: Bool {
        layout == .fits
    }

    /// The layout check has not answered yet.
    public var isChecking: Bool {
        intact && layout == .pending
    }

    public var allowsAction: Bool {
        isOpen && intact && fitsLayout
    }

    /// Why a whole text can never be sent, for the card to say; nil when it can be, or
    /// while it is being checked.
    public var refusal: String? {
        guard intact else { return Self.cappedRefusal }
        switch layout {
        case .pending, .fits: return nil
        case .overflows: return Self.layoutRefusal
        case .tooSlow: return Self.slowRefusal
        }
    }

    static let cappedRefusal = "Some characters were removed from this text, so it can't be sent."
    static let layoutRefusal = "Part of this text can't be shown on a card, so it can't be sent."
    static let slowRefusal = "This text is too slow to lay out, so it can't be sent."

    /// The text an action may send: `text` once it is all drawn, else nil.
    public var approvedText: String? {
        allowsAction ? text : nil
    }

    /// What the card draws now.
    public var shownText: String {
        isOpen ? text : collapsedText
    }

    /// Lines not drawn, a cut line counted as drawn.
    public var hiddenLines: Int {
        isOpen ? 0 : lineCount - Self.lines(in: collapsedText)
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
