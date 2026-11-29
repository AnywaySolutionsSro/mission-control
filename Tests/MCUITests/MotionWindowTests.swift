import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Motion never costs input (spec §8a.5), in a real window: the palette's field has the
/// keyboard as it is inserted, before its spring has drawn a frame, and keys typed then are
/// kept; a session fading out after a switch never takes the keyboard.
@MainActor
struct MotionWindowTests {
    @MainActor @Observable final class Shown {
        var palette = false
        var queries: [String] = []
    }

    struct PaletteStage: View {
        let shown: Shown
        let actions: PaletteActions

        var body: some View {
            ZStack(alignment: .top) {
                Color.clear
                if shown.palette {
                    CommandPaletteView(state: MotionWindowTests.state, actions: actions)
                        .transition(CommandMotion.transition(reduceMotion: false))
                }
            }
            .animation(CommandMotion.animation(reduceMotion: false), value: shown.palette)
        }
    }

    static var state: PaletteState {
        let index = CommandPalette.index(catalog: CommandPaletteTests.claude, agent: .claude)
        return PaletteState(sessionId: CommandPaletteTests.id, index: index, returnTo: .none)
    }

    func window(_ content: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.contentView = NSHostingView(rootView: content)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// A window on screen, as the composer's hit tests use: AppKit delivers clicks and
    /// SwiftUI runs appearance there. Closed by `defer` in the test.
    func shownWindow(_ content: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_000, height: 760), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    func editedField(in window: NSWindow) -> NSTextField? {
        (window.firstResponder as? NSTextView)?.delegate as? NSTextField
    }

    @Test func thePaletteFieldHasTheKeyboardFromItsFirstFrame() throws {
        let shown = Shown()
        var actions = PaletteActions(model: AppModel(now: Fixtures.now, clock: { Fixtures.now }))
        actions.setQuery = { shown.queries.append($0) }
        let window = window(PaletteStage(shown: shown, actions: actions))
        #expect(editedField(in: window) == nil)
        shown.palette = true
        // One layout pass, no waiting: the spring has not run, the field already edits.
        window.contentView?.layoutSubtreeIfNeeded()
        let field = try #require(editedField(in: window))
        #expect(field is KeyboardTakingField)
        for character in "co" {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: String(character), charactersIgnoringModifiers: String(character),
                isARepeat: false, keyCode: 0))
            window.sendEvent(event)
        }
        #expect(shown.queries.last == "co")
    }

    @Test func aSessionFadingOutNeverTakesTheKeyboard() async throws {
        let leaving = ComposerBox()
        let window = window(ComposerHarness(box: leaving).environment(\.sessionIsLeaving, true))
        try await Task.sleep(for: .milliseconds(50))
        let textView = try #require(ComposerWindowTests().find(ComposerTextView.self, in: window.contentView))
        #expect(leaving.focused)
        #expect(window.firstResponder !== textView)
        // The same composer, not leaving, takes it.
        let staying = ComposerBox()
        let other = self.window(ComposerHarness(box: staying))
        try await Task.sleep(for: .milliseconds(50))
        let otherView = try #require(ComposerWindowTests().find(ComposerTextView.self, in: other.contentView))
        #expect(other.firstResponder === otherView)
    }

    /// As it finishes fading out, a leaving session is drawn as nothing (the reference is the
    /// empty canvas), beside one that stays.
    @Test func aLeavingSessionEndsInvisible() {
        let pair = Canvas {
            HStack {
                Text(verbatim: "Leaving").modifier(SessionLeaving(isLeaving: true))
                Text(verbatim: "Staying").modifier(SessionLeaving(isLeaving: false))
            }
        }
        assertAppearances(of: pair, size: CGSize(width: 240, height: 60), named: "session-leaving")
    }

    // MARK: Leaving views are inert

    @MainActor @Observable final class Clicks {
        var count = 0
    }

    struct Clickable: View {
        let clicks: Clicks
        let isInert: Bool

        var body: some View {
            Button { clicks.count += 1 } label: {
                Color.blue.frame(width: 300, height: 200)
            }
            .buttonStyle(.plain)
            .modifier(Inert(isInert: isInert))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func click(_ window: NSWindow) async throws {
        let center = CGPoint(x: window.contentLayoutRect.midX, y: window.contentLayoutRect.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(50))
    }

    /// A card on its way out (answered with a click) takes no second click: a double-click
    /// on Approve never lands on the card that takes its place.
    @Test func aLeavingCardTakesNoClick() async throws {
        let live = Clicks()
        let liveWindow = shownWindow(Clickable(clicks: live, isInert: false))
        defer { liveWindow.close() }
        try await Task.sleep(for: .milliseconds(100))
        try await click(liveWindow)
        #expect(live.count == 1)
        let leaving = Clicks()
        let leavingWindow = shownWindow(Clickable(clicks: leaving, isInert: true))
        defer { leavingWindow.close() }
        try await Task.sleep(for: .milliseconds(100))
        try await click(leavingWindow)
        #expect(leaving.count == 0)
        _ = ArrivalTransition.transition(insertion: .cardArrive, removal: .cardResolve, reduceMotion: false)
        _ = Inert.transition
    }

    // MARK: Reopening a session

    /// A session left while reading history opens again at its newest row, following, with
    /// no stale pill: the fresh list and the follower agree.
    @Test func reopeningASessionLeftScrolledUpFollowsAtTheBottom() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.short, reset: true))
        let store = try #require(model.timelines["s-9b10"])
        let window = shownWindow(
            SessionsBoard(model: model, host: nil).frame(width: 1_000, height: 760)
                .environment(\.terminalLauncher, .inert).environment(\.terminalSurface, .preview))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        model.conversationScrolled(distanceFromBottom: 600, byUser: true, in: "s-9b10")
        #expect(store.follower.showsJumpToLatest)
        let left = try #require(SessionIsolationTests().findAll(ComposerTextView.self, in: window.contentView).first)
        model.select(session: "s-e5d2")
        window.contentView?.layoutSubtreeIfNeeded()
        // Past the cross-fade (the leaving view is gone): back within it, the same view comes
        // back, scrolled as it was.
        let faded = ContinuousClock.now + .seconds(30)
        while SessionIsolationTests().findAll(ComposerTextView.self, in: window.contentView).contains(where: { $0 === left }),
              ContinuousClock.now < faded {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        // Still reading while away: nothing moved it.
        #expect(!store.follower.isFollowing)
        model.select(session: "s-9b10")
        window.contentView?.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(30)
        while store.follower.showsJumpToLatest, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.follower.isFollowing)
        #expect(!store.follower.showsJumpToLatest)
    }
}
