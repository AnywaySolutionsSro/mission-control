import AppKit
import CoreText
import CryptoKit
import Foundation
import Observation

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
    /// How far a line's ink may reach past its own line box, as a share of the line's height,
    /// before it would overprint its neighbour.
    static let verticalTolerance: CGFloat = 0.25
    /// Time one measurement may take; a slower text is refused rather than waited for.
    static let budget: Duration = .milliseconds(50)
    private static let tallFrame: CGFloat = 10_000_000

    /// The verdict on `text` at `width`, measured now, on the calling thread: slower than
    /// `budget` is `.tooSlow`. `CardLayoutStore` runs it off the main thread.
    static func verdict(_ text: String, width: CGFloat = minTextWidth, budget: Duration = budget) -> LayoutVerdict {
        let clock = ContinuousClock()
        let start = clock.now
        let fits = measure(text, width: width)
        guard clock.now - start <= budget else { return .tooSlow }
        return fits ? .fits : .overflows
    }

    static func measure(_ text: String, width: CGFloat) -> Bool {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let setter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: tallFrame), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let range = CTFrameGetVisibleStringRange(frame)
        let covered = range.location == 0 && range.length == attributed.length
        // Core Text's frame lines are always an array of `CTLine`.
        let lines = CTFrameGetLines(frame) as! [CTLine]
        return covered && lines.allSatisfy { fits($0, width: width) }
    }

    /// The line's advance and ink stay within `width`, and its ink within its own box (less
    /// than `verticalTolerance` of its height above or below), so it overprints no neighbour.
    private static func fits(_ line: CTLine, width: CGFloat) -> Bool {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading) - CTLineGetTrailingWhitespaceWidth(line)
        let ink = CTLineGetImageBounds(line, nil)
        let reach = (ascent + descent + leading) * verticalTolerance
        let inkFits = ink.isNull || (ink.minX >= -tolerance && ink.maxX <= width + tolerance
            && ink.maxY <= ascent + reach && ink.minY >= -descent - reach)
        return advance <= width + tolerance && inkFits
    }
}

/// What the layout check says about a text.
public enum LayoutVerdict: Equatable, Sendable {
    /// Being measured: the action waits, the card says "Checking…".
    case pending
    case fits
    case overflows
    /// The measurement took longer than `CardTextLayout.budget`.
    case tooSlow
}

/// Layout verdicts by text, measured off the main thread so no text can freeze the window,
/// and kept (by the SHA-256 of the UTF-8 and the width, 512 at most) for the card's next
/// body and the action's re-check. Observed: a card redraws when its verdict arrives.
///
/// `.fits` and `.overflows` say what the text is and are kept. `.tooSlow` says how busy the
/// machine was: it is kept for `slowRetry` only, then the text is measured again.
@MainActor
@Observable
public final class CardLayoutStore {
    struct Key: Hashable, Sendable {
        let digest: SHA256.Digest
        let width: CGFloat

        init(_ text: String, width: CGFloat) {
            digest = SHA256.hash(data: Data(text.utf8))
            self.width = width
        }
    }

    public static let shared = CardLayoutStore()
    static let capacity = 512
    /// How long a `.tooSlow` verdict stands before the text is measured again.
    static let slowRetry: Duration = .seconds(30)

    private(set) var verdicts: [Key: LayoutVerdict] = [:]
    /// When each text measured too slow may be measured again.
    private(set) var slowUntil: [Key: ContinuousClock.Instant] = [:]
    @ObservationIgnored let now: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private var inFlight: [Key: Task<Void, Never>] = [:]
    @ObservationIgnored let width: CGFloat
    /// Tests that check what a text is, not how fast it lays out, give the shared store a
    /// budget no load can exceed.
    @ObservationIgnored var measure: @Sendable (String, CGFloat) -> LayoutVerdict
    /// Tests measure on the calling thread, so snapshots never show "Checking…".
    @ObservationIgnored var measuresInline = false

    init(width: CGFloat = CardTextLayout.minTextWidth,
         measure: @escaping @Sendable (String, CGFloat) -> LayoutVerdict = { CardTextLayout.verdict($0, width: $1) },
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.width = width
        self.measure = measure
        self.now = now
    }

    /// The known verdict on `text`, else `.pending` with a measurement started.
    public func verdict(for text: String) -> LayoutVerdict {
        let key = Key(text, width: width)
        if let known = verdicts[key] {
            return known
        }
        if let until = slowUntil[key] {
            if now() < until { return .tooSlow }
            slowUntil[key] = nil
        }
        if measuresInline {
            return measureNow(text)
        }
        if inFlight[key] == nil {
            let measure = measure
            let width = width
            inFlight[key] = Task.detached(priority: .userInitiated) { [weak self] in
                let verdict = measure(text, width)
                await self?.store(verdict, for: key)
            }
        }
        return .pending
    }

    /// Measures `text` here and keeps the verdict.
    @discardableResult
    func measureNow(_ text: String) -> LayoutVerdict {
        let verdict = measure(text, width)
        store(verdict, for: Key(text, width: width))
        return verdict
    }

    /// Waits for every measurement started so far.
    func settle() async {
        for task in Array(inFlight.values) {
            await task.value
        }
    }

    private func store(_ verdict: LayoutVerdict, for key: Key) {
        inFlight[key] = nil
        guard verdict != .tooSlow else {
            if slowUntil.count >= Self.capacity { slowUntil.removeAll(keepingCapacity: true) }
            slowUntil[key] = now() + Self.slowRetry
            return
        }
        if verdicts.count >= Self.capacity {
            verdicts.removeAll(keepingCapacity: true)
        }
        verdicts[key] = verdict
    }
}
