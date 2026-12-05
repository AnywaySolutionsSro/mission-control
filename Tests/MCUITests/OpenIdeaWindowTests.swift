import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// BUG1 in the real window: "Open Idea" gives the idea's card the keyboard and scrolls it
/// into view, whether the page was closed, open or loading; a late idea or a card drawn
/// again never takes the keyboard from where the user put it.
@MainActor
@Suite(.testWindows)
struct OpenIdeaWindowTests {
    typealias T = OpenIdeaTests
    typealias F = ProjectFixtures

    let base = OpenIdeaTests()

    /// The window as the app draws it, with `model` in it.
    func window(_ model: AppModel) -> NSWindow {
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        return window
    }

    func settled(_ condition: () -> Bool) async -> Bool {
        await SuggestionsFocusTests.settled(condition)
    }

    /// The idea's card holds the keyboard: the page says so, and the window's first
    /// responder is no longer the root's.
    func cardHasKeyboard(_ model: AppModel, in window: NSWindow, root: NSResponder?) async -> Bool {
        await settled { model.projectPage?.ideaWithKeyboard == T.ideaId && window.firstResponder !== root }
    }

    /// The root's keyboard, once it has taken it from the window.
    func rootResponder(_ window: NSWindow) async -> NSResponder? {
        #expect(await settled { window.firstResponder.map { $0 !== window } ?? false })
        return window.firstResponder
    }

    /// A while of turns of the run loop, for checks that something does not happen.
    func turns(_ count: Int = 60) async {
        var left = count
        _ = await settled {
            left -= 1
            return left <= 0
        }
    }

    /// A thread long enough to push the ideas out of view while the column sits at its bottom.
    static let longThread = (0..<40).map {
        F.message(10 + $0, $0.isMultiple(of: 2) ? .user : .supervisor, "Message \($0) of a long discussion about the project.",
                  age: TimeInterval(2_000 - $0))
    }

    /// The shown card lies inside the column's visible area, as the column measured it.
    func ideaIsInView(_ model: AppModel) -> Bool {
        model.projectPage?.revealedCardIsInView == true
    }

    @Test(.timeLimit(.minutes(15))) func fromHomeTheClosedPageOpensWithTheKeyboardOnTheIdea() async throws {
        let model = base.makeModel()
        // A host that serves the assistant: the page draws its goals board above the ideas too.
        model.apply(hostFeatures: [.supervisorAssistant])
        model.show(.home)
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        base.click(T.row, in: model)
        model.apply(.projectState(F.state(thread: Self.longThread)))
        #expect(await cardHasKeyboard(model, in: window, root: root))
        #expect(model.isShowingProject)
        #expect(model.projectPage?.revealedIdeaId == T.ideaId)
        #expect(await settled { ideaIsInView(model) }, "scrolled into view")
        #expect(model.projectPage?.keyboardRequest == nil, "used once")
    }

    @Test(.timeLimit(.minutes(15))) func anOpenPageMovesTheKeyboardToTheIdea() async throws {
        let model = base.makeModel()
        model.show(.home)
        // The window opens on Home, so AppKit's first key view is not the page's note field:
        // the root holds the keyboard, as it does when the page is opened later.
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        model.openProject(F.path)
        model.apply(.projectState(F.state(thread: Self.longThread)))
        #expect(await settled { model.projectPage?.hasLoaded == true && window.firstResponder === root })
        base.click(T.row, in: model)
        #expect(await cardHasKeyboard(model, in: window, root: root))
        #expect(await settled { ideaIsInView(model) }, "scrolled into view")
    }

    @Test(.timeLimit(.minutes(15))) func aLoadingPageGivesTheIdeaTheKeyboardWhenItArrives() async throws {
        let model = base.makeModel()
        model.show(.home)
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        model.openProject(F.path)
        base.click(T.row, in: model)
        #expect(await settled { model.projectPage?.hasLoaded == false && window.firstResponder === root })
        model.apply(.projectState(F.state(thread: Self.longThread)))
        #expect(await cardHasKeyboard(model, in: window, root: root))
        #expect(await settled { ideaIsInView(model) }, "scrolled into view")
    }

    /// The composer of the page, holding the keyboard.
    func focusComposer(_ model: AppModel, in window: NSWindow) async -> NSResponder? {
        model.projectPage?.focusComposer()
        #expect(await settled { window.firstResponder is NSTextView && model.editingFields == [.threadMessage] })
        return window.firstResponder
    }

    @Test(.timeLimit(.minutes(15))) func aLateIdeaLeavesTheKeyboardInTheComposer() async throws {
        let model = base.makeModel()
        model.show(.home)
        let window = window(model)
        defer { window.close() }
        _ = await rootResponder(window)
        model.openProject(F.path)
        base.click(T.row, in: model)
        #expect(await settled { model.projectPage != nil && window.firstResponder != nil })
        let composer = await focusComposer(model, in: window)
        model.apply(.projectState(F.state()))
        #expect(model.projectPage?.revealedIdeaId == T.ideaId)
        await turns()
        #expect(window.firstResponder === composer, "the composer keeps the keyboard")
        #expect(model.projectPage?.ideaWithKeyboard == nil)
    }

    @Test(.timeLimit(.minutes(15))) func aRepeatAsksAgainButACardDrawnAgainTakesNothing() async throws {
        let model = base.makeModel()
        model.show(.home)
        let window = window(model)
        defer { window.close() }
        let root = await rootResponder(window)
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        #expect(await settled { model.projectPage?.hasLoaded == true && window.firstResponder === root })
        base.click(T.row, in: model)
        #expect(await cardHasKeyboard(model, in: window, root: root))
        // Back to Home, where the feed is, and Open Idea again: the card has the keyboard again.
        model.show(.home)
        #expect(await settled { model.projectPage == nil && window.firstResponder != nil && !(window.firstResponder is NSText) })
        base.click(T.row, in: model)
        model.apply(.projectState(F.state()))
        #expect(await settled { model.projectPage?.ideaWithKeyboard == T.ideaId && !(window.firstResponder is NSText) })
        // The user writes in the composer; the card goes and comes back (Undo): it takes nothing.
        let composer = await focusComposer(model, in: window)
        model.dismissIdea(T.ideaId)
        #expect(await settled { model.projectPage?.idea(T.ideaId) == nil })
        model.undoToast()
        #expect(model.projectPage?.idea(T.ideaId) != nil)
        await turns()
        #expect(window.firstResponder === composer, "a card drawn again takes nothing")
        #expect(model.projectPage?.ideaWithKeyboard == nil)
    }
}
