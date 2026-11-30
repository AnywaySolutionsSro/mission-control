import SwiftUI

/// A suggestion's text and its button (LAY1). Wide enough (`inlineMinWidth`), the button sits
/// beside the text, at its top: on the title's line. Narrower, it goes on its own line under
/// the text, so it never takes the text's width. Subviews: the text, then the button (which
/// may be empty).
struct SuggestionHeadLayout: Layout {
    /// The narrowest the text and button take side by side.
    static let inlineMinWidth: CGFloat = 420
    static let spacing = Metrics.sm

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = Self.frames(width: proposal.width, subviews: subviews)
        return CGSize(width: frames.width, height: frames.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = Self.frames(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, frames.rects) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    /// The text's first baseline, so a row's icon lines up with the title.
    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        guard guide == .firstTextBaseline, let text = subviews.first else { return nil }
        let frames = Self.frames(width: bounds.width, subviews: subviews)
        return bounds.minY + text.dimensions(in: ProposedViewSize(width: frames.rects[0].width, height: nil))[guide]
    }

    /// Where the text and the button go in `width` (nil: as wide as the text would be).
    static func frames(width: CGFloat?, subviews: Subviews) -> (width: CGFloat, height: CGFloat, rects: [CGRect]) {
        guard let text = subviews.first else { return (0, 0, []) }
        let button = subviews.count > 1 ? subviews[1].sizeThatFits(.unspecified) : .zero
        let hasButton = button.width > 0 && button.height > 0
        let total = width ?? (text.sizeThatFits(.unspecified).width + (hasButton ? spacing + button.width : 0))
        let inline = isInline(width: total)
        let textWidth = max(0, inline && hasButton ? total - spacing - button.width : total)
        let textHeight = text.sizeThatFits(ProposedViewSize(width: textWidth, height: nil)).height
        let textRect = CGRect(x: 0, y: 0, width: textWidth, height: textHeight)
        guard hasButton else { return (total, textHeight, [textRect, .zero]) }
        if inline {
            let rect = CGRect(x: total - button.width, y: 0, width: button.width, height: button.height)
            return (total, max(textHeight, button.height), [textRect, rect])
        }
        let rect = CGRect(x: 0, y: textHeight + spacing, width: button.width, height: button.height)
        return (total, rect.maxY, [textRect, rect])
    }

    /// The button sits beside the text at this width.
    static func isInline(width: CGFloat) -> Bool {
        width >= inlineMinWidth
    }
}

/// Records each laid-out text a view reports (`reportsTextFit`), with its frame in its row
/// (`SuggestionRow.space`), and each row's size (`reportsRowBounds`): tests measure that the
/// whole text fits in its frame and that the frame lies inside the row. Nil in the app, where
/// nothing is recorded.
@MainActor
final class TextFitProbe {
    struct Fit: Equatable {
        let text: String
        /// In the row's coordinate space.
        let frame: CGRect
        var size: CGSize { frame.size }
    }

    private(set) var fits: [Fit] = []
    /// Each row's size, by the text it reported.
    private(set) var rows: [String: CGSize] = [:]

    func record(_ text: String, frame: CGRect) {
        fits.append(Fit(text: text, frame: frame))
    }

    func recordRow(_ text: String, size: CGSize) {
        rows[text] = size
    }
}

extension EnvironmentValues {
    @Entry var textFitProbe: TextFitProbe?
}

/// Tells the environment's `TextFitProbe`, if any, where `text` was laid out in its row, or
/// (`isRow`) the row's size.
struct ReportsTextFit: ViewModifier {
    let text: String
    var isRow = false
    @Environment(\.textFitProbe) private var probe

    func body(content: Content) -> some View {
        if let probe {
            content.onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(SuggestionRow.space)) }, action: { frame in
                if isRow {
                    probe.recordRow(text, size: frame.size)
                } else {
                    probe.record(text, frame: frame)
                }
            })
        } else {
            content
        }
    }
}

extension View {
    func reportsTextFit(_ text: String) -> some View {
        modifier(ReportsTextFit(text: text))
    }

    /// The row whose title is `text`: its bounds, for `TextFitProbe`.
    func reportsRowBounds(_ text: String) -> some View {
        modifier(ReportsTextFit(text: text, isRow: true))
    }
}
