import AppKit
import SwiftUI

/// The composer's mention chips: each accepted `@path`, `@agent` or `$skill` still in the draft
/// is tinted in place (`DraftMentions.ranges`). Only the drawing changes; the text stays plain,
/// so the caret, undo and the agent's copy of the message are exactly what was typed.
enum MentionChips {
    static var foreground: NSColor { NSColor(Palette.accent) }
    static var background: NSColor { NSColor(Palette.accentSoft) }

    /// Replaces the chips drawn in `layout` (whose text is `length` UTF-16 units long) with `ranges`.
    @MainActor
    static func draw(_ ranges: [NSRange], in layout: NSLayoutManager, length: Int) {
        let whole = NSRange(location: 0, length: length)
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        let attributes: [NSAttributedString.Key: Any] = [.backgroundColor: background, .foregroundColor: foreground]
        for range in ranges where NSMaxRange(range) <= length {
            layout.addTemporaryAttributes(attributes, forCharacterRange: range)
        }
    }
}
