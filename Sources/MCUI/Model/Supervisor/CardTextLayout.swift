import AppKit
import CoreText
import CryptoKit
import Foundation

/// The real layout is the authority on whether a card draws its text whole. Text rules
/// cannot predict how CoreText shapes a script (a virama after every Latin letter makes one
/// unbreakable run; native stacks of some scripts do too), so before an action is allowed
/// the exact string is laid out with the card's font at the narrowest width a card can have.
/// It fits when the laid-out range covers the whole string and every line's typographic
/// width and ink stay within that width.
enum CardTextLayout {
    /// The font `ExpandableText` draws with: the one that is measured.
    static var font: NSFont {
        NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    static let fontSize: CGFloat = 11.5
    /// The narrowest a proposal card can be. The project's supervisor column and the panel
    /// never lay a card out narrower (`minColumnWidth`, `minPanelWidth`).
    static let minCardWidth: CGFloat = 220
    /// The card's padding and the well's, on both sides.
    static let textInset: CGFloat = 2 * (Metrics.lg + Metrics.sm + 2)
    static let minTextWidth: CGFloat = minCardWidth - textInset
    /// A thread card sits `Metrics.xxl` in from the column's trailing edge.
    static let minColumnWidth: CGFloat = minCardWidth + Metrics.xxl + 2 * Metrics.xxs
    static let minPanelWidth: CGFloat = minCardWidth + 2 * Metrics.lg
    /// Points of ink or advance a line may pass its width by (antialiasing, side bearings).
    static let tolerance: CGFloat = 1
    private static let tallFrame: CGFloat = 10_000_000

    private static let cache = LayoutCache()

    /// `text` lays out whole at `width` (cached by the SHA-256 of its UTF-8 and the width).
    static func fits(_ text: String, width: CGFloat = minTextWidth) -> Bool {
        let key = LayoutCache.Key(digest: SHA256.hash(data: Data(text.utf8)), width: width)
        if let known = cache.value(for: key) {
            return known
        }
        let result = measure(text, width: width)
        cache.store(result, for: key)
        return result
    }

    static func measure(_ text: String, width: CGFloat) -> Bool {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let setter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: tallFrame), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let range = CTFrameGetVisibleStringRange(frame)
        let covered = range.location == 0 && range.length == attributed.length
        let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
        return covered && lines.allSatisfy { fits($0, width: width) }
    }

    private static func fits(_ line: CTLine, width: CGFloat) -> Bool {
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
        let ink = CTLineGetImageBounds(line, nil)
        let inkFits = ink.isNull || (ink.minX >= -tolerance && ink.maxX <= width + tolerance)
        return advance <= width + tolerance && inkFits
    }
}

/// A bounded, thread-safe memo of layout results.
final class LayoutCache: @unchecked Sendable {
    struct Key: Hashable {
        let digest: SHA256.Digest
        let width: CGFloat
    }

    static let capacity = 512

    // Guarded by `lock`.
    private var results: [Key: Bool] = [:]
    private let lock = NSLock()

    func value(for key: Key) -> Bool? {
        lock.withLock { results[key] }
    }

    func store(_ value: Bool, for key: Key) {
        lock.withLock {
            if results.count >= Self.capacity {
                results.removeAll(keepingCapacity: true)
            }
            results[key] = value
        }
    }
}
