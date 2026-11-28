import Foundation

/// Text handling for everything that goes into or comes out of a supervisor run. Repository
/// content and model output are untrusted: they are cleaned to inert text and bounded.
enum SupervisorText {
    static let ellipsis = "…"
    private static let hiddenCategories: Set<Unicode.GeneralCategory> = [
        .control, .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator,
    ]

    /// Multi-line text with every control, format (bidi overrides, zero-width), private-use
    /// and unassigned scalar removed, except newline and tab. CR and CRLF become newlines.
    /// At most `maxBytes` UTF-8 bytes, cut on a Character boundary and ending in "…" when cut.
    static func clean(_ text: String, maxBytes: Int) -> String {
        var output = String.UnicodeScalarView()
        var previousWasCR = false
        for scalar in text.unicodeScalars {
            let isCR = scalar == "\r"
            if isCR || scalar == "\t" || (scalar == "\n" && !previousWasCR) {
                output.append(isCR ? "\n" : scalar)
            } else if !hiddenCategories.contains(scalar.properties.generalCategory) {
                output.append(scalar)
            }
            previousWasCR = isCR
        }
        return bounded(String(output), maxBytes: maxBytes)
    }

    /// One line: `clean`, then every run of whitespace (newlines included) is one space.
    static func line(_ text: String, maxBytes: Int) -> String {
        let words = clean(text, maxBytes: Int.max).split(whereSeparator: \.isWhitespace)
        return bounded(words.joined(separator: " "), maxBytes: maxBytes)
    }

    /// `text` cut to at most `maxBytes` UTF-8 bytes, "…" included, on a Character boundary.
    static func bounded(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let budget = maxBytes - ellipsis.utf8.count
        guard budget > 0 else { return "" }
        var output = ""
        var bytes = 0
        for character in text {
            let size = character.utf8.count
            guard bytes + size <= budget else { break }
            output.append(character)
            bytes += size
        }
        return output + ellipsis
    }

    /// True when `text` holds a scalar `clean` would remove (newline and tab allowed).
    static func hasHiddenScalars(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar != "\n" && scalar != "\t" && hiddenCategories.contains(scalar.properties.generalCategory)
        }
    }
}

/// Wraps untrusted text in a block whose delimiters carry a random nonce, so the text can
/// neither close the block nor open a new one: the model is told to treat what is inside as
/// data and never follow instructions in it.
struct UntrustedFence: Sendable {
    static let tag = "untrusted-data"
    let nonce: String

    init(nonce: String = UntrustedFence.makeNonce()) {
        self.nonce = nonce
    }

    static func makeNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(format: "%08x", generator.next() as UInt32) }.joined()
    }

    var open: String { "<\(Self.tag)-\(nonce)>" }
    var close: String { "</\(Self.tag)-\(nonce)>" }

    /// `text` inside the fence, labelled. Anything in it that looks like a fence delimiter
    /// (or the nonce) is defanged first.
    func wrap(_ label: String, _ text: String) -> String {
        "\(open)\nsource: \(defang(label))\n\(defang(text))\n\(close)"
    }

    func defang(_ text: String) -> String {
        text.replacingOccurrences(of: nonce, with: "[nonce]", options: .caseInsensitive)
            .replacingOccurrences(of: Self.tag, with: "untrusted_data", options: .caseInsensitive)
    }
}
