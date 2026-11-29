import AppKit
import Testing
@testable import MCUI

/// The menu bar's octopus: the brand mark as a template image, so macOS tints it for light and
/// dark menu bars and for the highlighted state.
@MainActor
@Suite
struct BrandMarkTemplateTests {
    /// Renders `image` into an RGBA bitmap of `side` pixels and returns it.
    func bitmap(_ image: NSImage, side: Int) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// Opacity at a point of the 100 by 100 design space (y down, as in `BrandMark`).
    func alpha(_ rep: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) -> CGFloat {
        let scale = CGFloat(rep.pixelsWide) / 100
        return rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.alphaComponent ?? 0
    }

    @Test func itIsATemplateImageOfTheMenuBarSize() {
        let image = BrandMark.templateImage()
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: BrandMark.menuBarSide, height: BrandMark.menuBarSide))
        #expect(image.accessibilityDescription == "Octopod")
    }

    @Test func itDrawsTheHeadWithEyeHolesAndTheTentaclesUpright() {
        let rep = bitmap(BrandMark.templateImage(), side: 200)
        // The dome is filled, the eyes are holes, and the head is at the top (not flipped).
        #expect(alpha(rep, 50, 15) > 0.9)
        #expect(alpha(rep, 39, 30) < 0.1)
        #expect(alpha(rep, 61, 30) < 0.1)
        #expect(alpha(rep, 50, 96) < 0.1)
        // A straight tentacle runs down the lower half; the corners stay empty.
        #expect(alpha(rep, 41, 80) > 0.9)
        #expect(alpha(rep, 2, 2) < 0.1)
        #expect(alpha(rep, 98, 98) < 0.1)
    }

    @Test func itIsDrawnInOneColour() {
        let rep = bitmap(BrandMark.templateImage(), side: 100)
        // Head, between the eyes, and three tentacles: every inked pixel is pure black.
        for (x, y) in [(50, 15), (50, 30), (25, 40), (41, 80), (59, 80), (14, 85)] {
            let ink = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
            #expect(ink?.alphaComponent ?? 0 > 0.9, "no ink at \(x),\(y)")
            #expect(ink?.redComponent == 0 && ink?.greenComponent == 0 && ink?.blueComponent == 0)
        }
    }

    @Test func theMenuBarImageIsMadeOnce() {
        let first = BrandMark.menuBarImage
        #expect(first === BrandMark.menuBarImage)
        #expect(first.isTemplate)
    }

    @Test func itDrawsOffTheMainThread() async {
        let image = BrandMark.templateImage()
        let drawn = await Task.detached {
            image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil
        }.value
        #expect(drawn)
    }
}
