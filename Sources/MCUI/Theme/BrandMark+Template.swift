import AppKit
import SwiftUI

extension BrandMark {
    /// The side of the menu bar mark, in points.
    static let menuBarSide: CGFloat = 16

    /// The menu bar mark, made once: `MenuBarLabel` reads it on every evaluation of its body.
    static let menuBarImage = templateImage()

    /// The mark as a template image for the menu bar extra. A `MenuBarExtra` label shows images
    /// and text, not shapes, and a template image lets macOS tint the mark for light and dark
    /// menu bars and for the highlighted item. It is drawn in black from the same paths as
    /// `BrandMark`: the head filled even-odd (eye holes), then the traces. The drawing handler is
    /// `@Sendable` because AppKit may draw the image off the main thread.
    static func templateImage(side: CGFloat = menuBarSide) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { @Sendable rect in
            NSColor.black.setFill()
            let head = NSBezierPath(cgPath: Head().path(in: rect).cgPath)
            head.windingRule = .evenOdd
            head.fill()
            NSBezierPath(cgPath: Traces().path(in: rect).cgPath).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Octopod"
        return image
    }
}
