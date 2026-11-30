import Foundation
import MCProtocol

/// What text a standing grant may send as a session's prompt or message (owner's ruling on the
/// A16 review): never a slash command, and never an `@` mention, which the CLI may resolve by
/// reading a file without asking for Read. Checked at the gate (`grantVerdict`) and again by the
/// engine (`HostEngine.performGranted`), so the rules hold whatever tool wrote the text.
enum GrantText {
    static let command = "a grant never sends a command"
    static let mention = "a grant never sends an @ mention"

    /// Why `text` may not be sent under a grant, or nil: its first scalar that is not white
    /// space is `/`, or an `@` is followed by anything but white space (a file, an agent or an
    /// address alike: an e-mail address stays a card too). It stands on its own, whatever cleaned
    /// the text before: control and format scalars (Cc, Cf, such as U+200B and U+FEFF) are
    /// dropped, white space kept, and the rest is compared after compatibility mapping (NFKC), so
    /// look-alikes such as U+FF0F, U+FF20 and U+FE6B count as `/` and `@`.
    static func refusal(_ text: String) -> String? {
        let scalars = Array(folded(text).unicodeScalars)
        if scalars.first(where: { !$0.properties.isWhitespace }) == "/" { return command }
        for (index, scalar) in scalars.enumerated() where scalar == "@" {
            guard index + 1 < scalars.count else { continue }
            if !scalars[index + 1].properties.isWhitespace { return mention }
        }
        return nil
    }

    /// `text` without its control and format scalars (white space kept), compatibility-mapped.
    static func folded(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let category = scalar.properties.generalCategory
            if (category == .control || category == .format) && !scalar.properties.isWhitespace { continue }
            kept.append(scalar)
        }
        return String(kept).precomposedStringWithCompatibilityMapping
    }

    /// The text an action would send: a brief's prompt or a message; nil for anything else.
    static func sent(by action: ThreadAction) -> String? {
        switch action {
        case .startBrief(let brief): brief.prompt
        case .replyToSession(_, let text): text
        default: nil
        }
    }
}
