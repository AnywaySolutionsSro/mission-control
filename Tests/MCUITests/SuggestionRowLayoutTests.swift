import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// LAY1: a suggestion row's button sits on the title's line in a wide row and on its own line
/// under the text in a narrow one; the title is never cut; the detail shows four lines.
@MainActor
struct SuggestionRowLayoutTests {
    typealias S = SuggestionFixtures

    static func feed(_ items: [Suggestion]) -> (AppModel, SuggestionsFeed) {
        let model = Models.typical()
        model.apply(.suggestions(items: items, more: 0, mutes: []))
        return (model, SuggestionsFeed(model: model, store: model.suggestions))
    }

    static func height(of view: some View, width: CGFloat) -> CGFloat {
        let controller = NSHostingController(rootView: view.frame(width: width))
        return controller.sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }

    @Test func aWideRowPutsItsButtonOnTheTitlesLine() {
        let (_, withButton) = Self.feed([S.rg])
        let (_, without) = Self.feed([S.item(.brewFormula, "ripgrep", title: "Update ripgrep", detail: "14.1.0 → 14.1.1 (Homebrew)")])
        // Wide: the button takes no line of its own, so the row is no taller than its text
        // and the button beside it.
        let wide = Self.height(of: withButton, width: 760)
        #expect(wide - Self.height(of: without, width: 760) < 20)
        // Narrow: the button has its own line under the text.
        let narrow = Self.height(of: withButton, width: 400)
        #expect(narrow - Self.height(of: without, width: 400) >= Metrics.pillHeight)
    }

    @Test func aLongTitleWrapsInsteadOfBeingCut() {
        let probe = TextFitProbe()
        let (_, feed) = Self.feed([LayoutFixtures.longIdea, LayoutFixtures.longHook])
        for width: CGFloat in [360, 520, 900] {
            _ = renderPNG(
                NSHostingController(rootView: feed.environment(\.textFitProbe, probe).frame(width: width)),
                size: CGSize(width: width, height: 600))
        }
        #expect(probe.fits.count >= 6)
        for fit in probe.fits {
            #expect(fit.size.height + 1 >= SupervisorPageLayoutTests.height(of: fit.text, width: fit.size.width))
        }
    }

    @Test func theHeadLaysOutWithoutAWidthAndWithNothingInIt() {
        // No width offered: as wide as its text and button side by side.
        let free = SuggestionHeadLayout {
            Text(verbatim: "Update ripgrep")
            Text(verbatim: "Update…")
        }
        .fixedSize()
        let size = NSHostingController(rootView: free).sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        #expect(size.width > 0 && size.height > 0)
        let alone = SuggestionHeadLayout { Text(verbatim: "Update ripgrep") }.fixedSize()
        #expect(NSHostingController(rootView: alone).sizeThatFits(in: CGSize(width: 10_000, height: 10_000)).width > 0)
        // Empty, and asked for a baseline it does not give: nothing breaks.
        let empty = HStack(alignment: .firstTextBaseline) {
            SuggestionHeadLayout {}
            Text(verbatim: "x")
        }
        let lastBaseline = HStack(alignment: .lastTextBaseline) {
            SuggestionHeadLayout { Text(verbatim: "a") }
            Text(verbatim: "x")
        }
        #expect(renderPNG(NSHostingController(rootView: empty), size: CGSize(width: 200, height: 40)) != nil)
        #expect(renderPNG(NSHostingController(rootView: lastBaseline), size: CGSize(width: 200, height: 40)) != nil)
    }

    /// A click in the composer's text tells its owner, through one click recogniser that
    /// never delays the text view's own handling of the mouse.
    @Test func aClickInTheComposerTextIsReported() throws {
        let text = ComposerTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        var clicks = 0
        text.onClick = { clicks += 1 }
        text.onClick = { clicks += 1 }
        let recognizer = try #require(text.clickRecognizer)
        #expect(text.gestureRecognizers.filter { $0 === recognizer }.count == 1 && !recognizer.delaysPrimaryMouseButtonEvents)
        text.clicked(recognizer)
        #expect(clicks == 1)
        // None asked for: none installed.
        let plain = ComposerTextView(frame: .zero)
        plain.onClick = nil
        #expect(plain.clickRecognizer == nil)
    }
}
