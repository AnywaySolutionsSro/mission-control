import Foundation
import MCProtocol

/// Sanitizes untrusted text for display, reading at most a bounded prefix so a
/// multi-megabyte payload never gets scanned in full on the main actor.
enum CardText {
    /// Scalars read per allowed output Character. `TextSanitizer` caps output at
    /// `maxLength * 4` UTF-8 bytes and `reveal` never drops a scalar, so a prefix
    /// of more than `maxLength * 4` scalars always comes back truncated, with `…`.
    private static let scanFactor = 5

    /// A prefix cut (`boundedPrefix`) always reads as truncated: `reveal` drops no scalar, so
    /// more than `maxLength * 4` of them never fit (see `scanFactor`).
    static func reveal(_ s: String, maxLength: Int) -> RevealedText {
        TextSanitizer.reveal(boundedPrefix(s, maxLength: maxLength) ?? s, maxLength: maxLength)
    }

    /// Each line revealed on its own and joined with "␤" plus a real line break, so a
    /// newline reads as one while a wrapped line cannot pass for two. `maxLength` bounds the
    /// whole text. Nothing else is hidden or dropped.
    static let lineBreak = "␤\n"

    static func revealLines(_ s: String, maxLength: Int) -> RevealedText {
        var budget = maxLength
        var lines: [String] = []
        var hidden = false
        for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            guard budget > 0 else { return RevealedText(text: lines.joined(separator: lineBreak), hadHiddenCharacters: hidden, truncated: true) }
            let revealed = reveal(String(line), maxLength: budget)
            lines.append(revealed.text)
            hidden = hidden || revealed.hadHiddenCharacters
            guard !revealed.truncated else {
                return RevealedText(text: lines.joined(separator: lineBreak), hadHiddenCharacters: hidden, truncated: true)
            }
            budget -= revealed.text.count + lineBreak.count
        }
        return RevealedText(text: lines.joined(separator: lineBreak), hadHiddenCharacters: hidden, truncated: false)
    }

    static func plain(_ s: String, maxLength: Int) -> String {
        plainResult(s, maxLength: maxLength).text
    }

    /// `plain`, and whether it cut anything: the sanitizer's own cut (its result differs from
    /// an uncut sanitization, as UTF-8), a sanitizer limit (`SanitizedText.capped`), or the
    /// bounded prefix's. A cut text always ends with `…`, unless only a limit changed it.
    static func plainResult(_ s: String, maxLength: Int) -> (text: String, truncated: Bool) {
        let prefix = boundedPrefix(s, maxLength: maxLength)
        let source = prefix ?? s
        let result = TextSanitizer.plainResult(source, maxLength: maxLength)
        let text = result.text
        if prefix == nil {
            let uncut = TextSanitizer.plain(source, maxLength: source.utf8.count + 1)
            return (text, result.capped || !text.utf8.elementsEqual(uncut.utf8))
        }
        return (text.hasSuffix("…") ? text : ellipsized(text, maxLength: maxLength), true)
    }

    /// Whether `plain` shows `s` uncut.
    static func plainFits(_ s: String, maxLength: Int) -> Bool {
        !plainResult(s, maxLength: maxLength).truncated
    }

    /// `text` ending with `…`, within `maxLength` Characters and `maxLength * 4` bytes.
    static func ellipsized(_ text: String, maxLength: Int) -> String {
        var kept = text
        while !kept.isEmpty, kept.count + 1 > maxLength || kept.utf8.count + 3 > maxLength * 4 {
            kept.removeLast()
        }
        return kept + "…"
    }

    /// The first `maxLength * scanFactor` scalars, or nil when `s` is no longer than that.
    private static func boundedPrefix(_ s: String, maxLength: Int) -> String? {
        let scalars = s.unicodeScalars
        let limit = maxLength * scanFactor
        guard let end = scalars.index(scalars.startIndex, offsetBy: limit, limitedBy: scalars.endIndex),
              end < scalars.endIndex else { return nil }
        return String(scalars[..<end])
    }

    /// The last path component, sanitized: the display name for a project path.
    static func projectName(_ path: String) -> String {
        plain(URL(fileURLWithPath: path).lastPathComponent, maxLength: AppModel.Limits.name)
    }
}

/// Compact relative ages: `now`, `48s`, `12m`, `3h`, `2d`.
enum Age {
    static func format(from date: Date, to now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        switch seconds {
        case ..<5: return "now"
        case ..<60: return "\(seconds)s"
        case ..<3_600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3_600)h"
        default: return "\(seconds / 86_400)d"
        }
    }
}
