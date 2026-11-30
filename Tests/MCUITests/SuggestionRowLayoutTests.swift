import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// LAY1: a suggestion row's button sits on the title's line in a wide row and on its own line
/// under the text in a narrow one; the title is never cut; the detail shows four lines.
@MainActor
@Suite(.testWindows)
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

    /// A click in the docked composer's text closes what is over the Supervisor page's
    /// thread, and the text view's own mouse handling still runs after it. The text view is
    /// made unselectable for the click: a selectable one runs AppKit's mouse-tracking loop,
    /// which in the test process waits for, or swallows, events the test runner needs.
    @Test(.timeLimit(.minutes(15))) func aClickInTheComposerClosesTheOverlays() async throws {
        let (model, _) = SupervisorPageFixtures.page()
        model.supervisorPageResized(to: 900)
        #expect(model.toggleGoalsColumn() && model.toggleFeedColumn())
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SupervisorPage(model: model).frame(width: 900, height: 820))
        let all = { PanelMotionTests.all(ComposerTextView.self, in: window.contentView) }
        #expect(await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            return !all().isEmpty
        })
        let text = try #require(all().first)
        text.isSelectable = false
        let point = text.convert(CGPoint(x: 10, y: 5), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        text.mouseDown(with: click)
        #expect(model.supervisorPage.columns.goals == .hidden && model.supervisorPage.columns.feed == .hidden)
    }
}
