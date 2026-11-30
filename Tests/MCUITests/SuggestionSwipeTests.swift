import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Two-finger swipes on a suggestion row: right does what the row's button does, left what its
/// menu's Dismiss does, with Undo; the scroll events as AppKit sends them; the mid-swipe hints.
@MainActor
@Suite(.testWindows)
struct SuggestionSwipeTests {
    typealias S = SuggestionFixtures
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    func row(_ model: AppModel, _ item: Suggestion, tracker: SwipeTracker = SwipeTracker()) -> SuggestionRow {
        SuggestionRow(
            model: model, store: model.suggestions, row: SuggestionRowModel(item), isSelected: false, onTap: { _ in },
            tracker: tracker)
    }

    /// Fingers `total` points sideways, then lifted.
    @discardableResult
    func swipe(_ view: SuggestionRow, by total: CGFloat) -> [Bool] {
        var taken = [view.receive(SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0))]
        for step in 1...10 {
            taken.append(view.receive(SwipeEvent(phase: .changed, dx: total / 10, dy: 0, time: Double(step) * 0.2)))
        }
        taken.append(view.receive(SwipeEvent(phase: .ended, dx: 0, dy: 0, time: 2.05)))
        return taken
    }

    // MARK: The same actions as the buttons

    @Test func swipingRightDoesWhatTheButtonDoesAndNoMore() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        let byButton = makeModel()
        byButton.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        row(byButton, S.npm).act()

        let view = row(model, S.npm)
        #expect(view.swipeOffers == SwipeOffers(open: true, dismiss: true))
        swipe(view, by: 220)
        // An update shows its command first, exactly as its button does, and sends nothing.
        #expect(model.suggestions.armed == S.npm.id && byButton.suggestions.armed == S.npm.id)
        #expect(model.suggestions.selection == byButton.suggestions.selection)
        #expect(sent.all.isEmpty)
        // With the command shown the button is gone, so a second swipe right does nothing.
        #expect(view.swipeOffers == SwipeOffers(open: false, dismiss: true))
        swipe(view, by: 220)
        #expect(model.suggestions.armed == S.npm.id && sent.all.isEmpty)
    }

    @Test func swipingRightCopiesWhereTheButtonCopies() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.docker], more: 0, mutes: []))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("octopod-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        model.suggestions.copy = SuggestionPasteboard(pasteboard: pasteboard).write
        swipe(row(model, S.docker), by: 220)
        #expect(pasteboard.string(forType: .string) == "brew upgrade --cask docker")
        #expect(model.suggestions.copied == S.docker.id)
    }

    @Test func swipingLeftDismissesLikeTheMenuWithUndo() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        let byMenu = makeModel()
        byMenu.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        let menuSent = SentMessages()
        byMenu.onSend = { menuSent.record($0) }
        SuggestionMenu(model: byMenu, store: byMenu.suggestions, row: SuggestionRowModel(S.npm)).dismiss()

        swipe(row(model, S.npm), by: -220)
        // Gone at once, with Undo; nothing sent while the toast shows.
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id])
        #expect(model.suggestions.badgeCount == 1)
        #expect(model.toast?.canUndo == true && model.toast?.message == AppModel.suggestionDismissedMessage)
        #expect(sent.all.isEmpty)
        model.dismissToast()
        #expect(sent.all == menuSent.all)
        #expect(sent.all == [.dismissSuggestion(id: S.npm.id)])
        #expect(model.suggestions.rows.map(\.id) == byMenu.suggestions.rows.map(\.id))
        // A refusal shows the row again, as it does for the menu's.
        model.apply(.failure(HostError(.unknownItem, message: "no", subject: HostErrorSubject(request: SuggestionsStore.dismissRequest))))
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id, S.npm.id])
    }

    @Test func undoPutsTheRowBackAndSendsNothing() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        swipe(row(model, S.rg), by: -220)
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id])
        // The host's next feed keeps it hidden while the toast shows.
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id])
        model.undoToast()
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id, S.npm.id])
        #expect(model.toast == nil && sent.all.isEmpty)
        // Undo after the toast went changes nothing.
        model.suggestions.releaseDismiss(S.rg.id)
        #expect(model.suggestions.rows.count == 2)
    }

    @Test func aDismissalHeldWhileTheLinkDropsIsNotSent() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        swipe(row(model, S.rg), by: -220)
        model.apply(ConnectionState.connecting)
        #expect(model.suggestions.rows.count == 2)
        model.dismissToast()
        #expect(sent.all.isEmpty)
        #expect(model.toast?.kind == .error && model.toast?.message == AppModel.suggestionNotDismissedMessage)
        #expect(model.suggestions.rows.count == 2)
        // Offline, a swipe offers nothing and does nothing.
        let view = row(model, S.rg)
        #expect(view.swipeOffers == SwipeOffers(open: false, dismiss: false))
        #expect(swipe(view, by: -220).dropFirst().dropLast().allSatisfy { $0 })
        model.swipeDismissSuggestion(S.rg.id, in: model.suggestions)
        #expect(model.suggestions.rows.count == 2 && model.toast?.canUndo != true)
    }

    @Test func theLinkBackBeforeTheToastGoesStillSendsTheDismissal() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        swipe(row(model, S.rg), by: -220)
        model.apply(ConnectionState.connecting)
        model.apply(ConnectionState.connected)
        model.dismissToast()
        #expect(sent.all.last == .dismissSuggestion(id: S.rg.id))
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id])
    }

    @Test func aRowTheHostDroppedMeanwhileSendsNothing() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        swipe(row(model, S.rg), by: -220)
        model.apply(.suggestions(items: [S.npm], more: 0, mutes: []))
        model.dismissToast()
        #expect(sent.all.isEmpty)
        #expect(model.suggestions.commitDismiss("nothing") == nil)
        #expect(!model.suggestions.holdDismiss("nothing"))
    }

    @Test func aRowKeptForItsResultLeavesWithoutUndo() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        model.apply(.updateProgress(id: S.rg.id, state: .succeeded, logTail: "done\n"))
        model.apply(.suggestions(items: [S.npm], more: 0, mutes: []))
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id, S.npm.id])
        swipe(row(model, S.rg), by: -220)
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id])
        #expect(model.toast == nil && sent.all.isEmpty)
    }

    @Test func aHeldRowWithAResultStaysHiddenUntilUndo() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        model.apply(.updateProgress(id: S.rg.id, state: .failed(status: 1), logTail: "no\n"))
        swipe(row(model, S.rg), by: -220)
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id])
        model.undoToast()
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id, S.npm.id])
        #expect(model.suggestions.runs[S.rg.id]?.result != nil)
    }

    @Test func theButtonOnlyOffersWhatItShows() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        let none = S.item(.environment, "p:x", title: "Nothing to do")
        model.apply(.suggestions(items: [S.rg, none], more: 0, mutes: []))
        #expect(row(model, none).swipeOffers == SwipeOffers(open: false, dismiss: true))
        model.apply(.updateProgress(id: S.rg.id, state: .running, logTail: ""))
        #expect(row(model, S.rg).swipeOffers.open == false)
        model.apply(.updateProgress(id: S.rg.id, state: .succeeded, logTail: ""))
        #expect(row(model, S.rg).swipeOffers.open == false)
    }

    @Test func theRowSpringsBackAndPlaysTheHapticAtTheThreshold() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        let tracker = SwipeTracker()
        var haptics = 0
        tracker.haptic = { haptics += 1 }
        let view = row(model, S.rg, tracker: tracker)
        #expect(!view.receive(SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0)))
        #expect(view.receive(SwipeEvent(phase: .changed, dx: -40, dy: 0, time: 0.2)))
        #expect(tracker.offset == -40 && tracker.armed == nil)
        #expect(view.receive(SwipeEvent(phase: .changed, dx: -40, dy: 0, time: 0.4)))
        #expect(tracker.armed == .dismiss && haptics == 1)
        #expect(tracker.progress == 1)
        _ = view.receive(SwipeEvent(phase: .changed, dx: 60, dy: 0, time: 0.6))
        #expect(tracker.offset == -20 && haptics == 2)
        #expect(tracker.progress == 20 / tracker.threshold)
        _ = view.receive(SwipeEvent(phase: .cancelled, dx: 0, dy: 0, time: 0.7))
        #expect(tracker.offset == 0 && tracker.armed == nil)
        #expect(sent.all.isEmpty && model.suggestions.armed == nil)
        // Momentum after it is the row's and does nothing.
        #expect(view.receive(SwipeEvent(phase: .momentum, dx: -80, dy: 0, time: 0.8)))
        #expect(tracker.offset == 0)
        // Under Reduce Motion the spring back is not animated, and still lands at rest.
        #expect(SwipeTracker.settleAnimation(reduceMotion: true) == nil)
        #expect(SwipeTracker.settleAnimation(reduceMotion: false) != nil)
        SwipeTracker.playHaptic()
    }

    @Test func aVerticalScrollOverTheRowIsLeftToTheFeed() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        let tracker = SwipeTracker()
        let view = row(model, S.rg, tracker: tracker)
        #expect(!view.receive(SwipeEvent(phase: .began, dx: 0, dy: 2, time: 0)))
        #expect(!view.receive(SwipeEvent(phase: .changed, dx: 3, dy: 20, time: 0.1)))
        #expect(!view.receive(SwipeEvent(phase: .changed, dx: 200, dy: 0, time: 0.2)))
        #expect(tracker.offset == 0)
    }

    // MARK: Help, keys and VoiceOver

    @Test func theHelpNamesTheSwipesAndTheKeys() {
        let help = SuggestionRow.swipeHelp(SuggestionRowModel(S.ideaItem))
        #expect(help == "Swipe right with two fingers to Open Idea (↩), left to dismiss (D or ⌫)")
        #expect(SuggestionRow.swipeHelp(SuggestionRowModel(S.item(.environment, "p:y", title: "t"))) == "Swipe left with two fingers to dismiss (D or ⌫)")
        #expect(SuggestionRow.dismissTitle == "Dismiss")
    }

    @Test func voiceOversDismissIsTheMenus() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        row(model, S.rg).dismiss()
        #expect(sent.all == [.dismissSuggestion(id: S.rg.id)])
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id])
    }

    @Test func deleteDismissesLikeD() {
        #expect(SuggestionKey(.delete) == .dismiss)
        #expect(SuggestionKey(KeyInput(key: KeyEquivalent.delete.character, modifiers: .command)) == nil)
        // ⇧S arrives as "S" with Shift, or as the catalog spells it; Caps Lock's "S" alone too.
        #expect(SuggestionKey(KeyInput(key: "S", modifiers: .shift)) == .snoozeWeek)
        #expect(SuggestionKey(KeyInput(key: "s", modifiers: .shift)) == .snoozeWeek)
        #expect(SuggestionKey(KeyInput(key: "S", modifiers: [])) == .snoozeWeek)
        #expect(SuggestionKey(KeyInput(key: "s", modifiers: [.shift, .option])) == nil)
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        let view = SuggestionsFeed(model: model, store: model.suggestions)
        view.take(S.npm.id)
        #expect(view.handle(FakeKeyPress(key: .delete, modifiers: [])) == .handled)
        #expect(sent.all.last == .dismissSuggestion(id: S.npm.id))
    }

    @Test func theCatalogListsTheFeedsKeysAsTheFeedReadsThem() {
        let rows = ShortcutCatalog.suggestions
        #expect(!rows.isEmpty && rows.allSatisfy { $0.scope == .suggestions })
        for shortcut in rows {
            #expect(SuggestionKey(shortcut.keys)?.intent == shortcut.intent || shortcut.intent == .cancel, "\(shortcut.id)")
        }
        #expect(rows.first { $0.intent == .actOnSuggestion }?.hint == "↩")
        #expect(rows.filter { $0.intent == .dismissSuggestion }.map(\.hint) == ["D", "⌫"])
        #expect(rows.filter { $0.intent == .snoozeSuggestionDay || $0.intent == .snoozeSuggestionWeek }.map(\.hint) == ["S", "⇧S"])
        #expect(ShortcutGroup.title(for: .suggestions) == "Suggestions")
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        #expect(!model.activeShortcuts.contains { $0.scope == .suggestions })
        model.suggestions.keyboardChanged(true)
        #expect(model.activeShortcuts.contains { $0.scope == .suggestions })
    }

    // MARK: AppKit's events

    static func scroll(
        dx: Int32, dy: Int32 = 0, phase: Int64 = 0, momentum: Int64 = 0, inverted: Bool = true, precise: Bool = true
    ) throws -> NSEvent {
        let units: CGScrollEventUnit = precise ? .pixel : .line
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
        // The "natural scrolling" flag of the event (kCGScrollWheelEventInvertedDirection).
        cg.setIntegerValueField(try #require(CGEventField(rawValue: 137)), value: inverted ? 1 : 0)
        cg.timestamp = 1_500_000_000
        return try #require(NSEvent(cgEvent: cg))
    }

    @Test func scrollEventsAreReadAsTheFingersMove() throws {
        // Natural scrolling: the content follows the fingers, so the deltas are theirs.
        let natural = try #require(SwipeEvent(try Self.scroll(dx: 12, dy: -3, phase: 1)))
        #expect(natural == SwipeEvent(phase: .began, dx: 12, dy: -3, time: 1.5))
        // The other setting: the reverse.
        let classic = try #require(SwipeEvent(try Self.scroll(dx: 12, dy: -3, phase: 2, inverted: false)))
        #expect(classic == SwipeEvent(phase: .changed, dx: -12, dy: 3, time: 1.5))
        #expect(SwipeEvent(try Self.scroll(dx: 0, phase: 4))?.phase == .ended)
        #expect(SwipeEvent(try Self.scroll(dx: 0, phase: 8))?.phase == .cancelled)
        #expect(SwipeEvent(try Self.scroll(dx: 0, phase: 128))?.phase == .other)
        for momentum in [Int64(1), 2, 3] {
            #expect(SwipeEvent(try Self.scroll(dx: 5, momentum: momentum))?.phase == .momentum)
        }
        // A mouse wheel, and anything that is not a scroll, is not a swipe.
        #expect(SwipeEvent(try Self.scroll(dx: 1, phase: 1, precise: false)) == nil)
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "a",
            charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        #expect(SwipeEvent(key) == nil)
    }

    @Test func theCatcherTakesOnlyGesturesThatStartOnItsRow() throws {
        var added: ((NSEvent) -> NSEvent?)?
        var removed = 0
        let catcher = SwipeCatcherView()
        catcher.addMonitor = { mask, handler in
            #expect(mask == .scrollWheel)
            added = handler
            return "token"
        }
        catcher.removeMonitor = { token in
            #expect(token as? String == "token")
            removed += 1
        }
        var received: [SwipeEvent] = []
        catcher.receive = { received.append($0); return $0.phase != .began }
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        catcher.frame = CGRect(x: 0, y: 100, width: 400, height: 60)
        window.contentView?.addSubview(catcher)
        let handler = try #require(added)
        #expect(catcher.hitTest(CGPoint(x: 10, y: 120)) == nil, "clicks go to the row")

        let began = SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0)
        let changed = SwipeEvent(phase: .changed, dx: 30, dy: 0, time: 0.1)
        // Started outside the row: none of it is the row's.
        #expect(!catcher.route(began, window: window, at: CGPoint(x: 10, y: 20)))
        #expect(!catcher.route(changed, window: window, at: CGPoint(x: 10, y: 120)))
        // Started in another window, or in none: the same.
        let other = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        #expect(!catcher.route(began, window: other, at: CGPoint(x: 10, y: 120)))
        #expect(!catcher.route(began, window: nil, at: CGPoint(x: 10, y: 120)))
        #expect(received.isEmpty)
        // Started on the row: every event of the gesture is, wherever the pointer is.
        #expect(!catcher.route(began, window: window, at: CGPoint(x: 10, y: 120)))
        #expect(catcher.route(changed, window: window, at: CGPoint(x: 10, y: 20)))
        #expect(received.count == 2)

        // Through AppKit's monitor: a taken event is swallowed, any other passes on.
        catcher.windowOf = { _ in window }
        let event = try Self.scroll(dx: 30, phase: 2)
        #expect(handler(event) == nil)
        let mouse = try Self.scroll(dx: 1, phase: 2, precise: false)
        #expect(handler(mouse) === mouse)
        catcher.removeFromSuperview()
        #expect(removed == 1)
        // Out of the window, the monitor is gone: an event that still arrives passes on.
        #expect(handler(event) === event)
    }

    /// A window with a feed scrolled over a composer: `catcher` is a row in the feed's
    /// document, scrolled so its lower part lies under the composer.
    static func feedWindow(_ catcher: SwipeCatcherView) -> (NSWindow, NSView) {
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        // The feed shows y 100…300 of the window; the composer is below it, y 0…100.
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 100, width: 400, height: 200))
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        scroll.documentView = document
        root.addSubview(scroll)
        let composer = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 100))
        root.addSubview(composer)
        // The row spans document y 0…60; scrolled to show document y 30…230, its lower
        // half is clipped off under the composer.
        catcher.frame = CGRect(x: 0, y: 0, width: 400, height: 60)
        document.addSubview(catcher)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 30))
        scroll.reflectScrolledClipView(scroll.contentView)
        return (window, root)
    }

    @Test func aGestureOverTheRowsClippedPartIsNotTheRows() {
        let catcher = SwipeCatcherView()
        catcher.addMonitor = { _, _ in "token" }
        catcher.removeMonitor = { _ in }
        catcher.receive = { $0.phase != .began }
        let (window, _) = Self.feedWindow(catcher)
        defer { window.close() }
        let began = SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0)
        let changed = SwipeEvent(phase: .changed, dx: 30, dy: 0, time: 0.1)
        // Window y 115 is document y 45: the row's visible part.
        #expect(catcher.visibleRect.intersection(catcher.bounds).height == 30)
        #expect(!catcher.route(began, window: window, at: CGPoint(x: 10, y: 115)))
        #expect(catcher.route(changed, window: window, at: CGPoint(x: 10, y: 115)))
        // Window y 80 is the composer, over the row's clipped part (document y 10).
        #expect(catcher.bounds.contains(catcher.convert(CGPoint(x: 10, y: 80), from: nil)))
        #expect(!catcher.route(began, window: window, at: CGPoint(x: 10, y: 80)))
        #expect(!catcher.route(changed, window: window, at: CGPoint(x: 10, y: 80)))
    }

    @Test func aGestureOverAnOverlayOnTheRowIsNotTheRows() {
        let catcher = SwipeCatcherView()
        catcher.addMonitor = { _, _ in "token" }
        catcher.removeMonitor = { _ in }
        catcher.receive = { $0.phase != .began }
        let (window, root) = Self.feedWindow(catcher)
        defer { window.close() }
        // A toast laid over the row's visible part, at window x 200…400.
        root.addSubview(NSView(frame: CGRect(x: 200, y: 100, width: 200, height: 40)))
        let began = SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0)
        let changed = SwipeEvent(phase: .changed, dx: 30, dy: 0, time: 0.1)
        #expect(!catcher.route(began, window: window, at: CGPoint(x: 300, y: 115)))
        #expect(!catcher.route(changed, window: window, at: CGPoint(x: 300, y: 115)))
        // Beside the toast, the row is uncovered.
        #expect(!catcher.route(began, window: window, at: CGPoint(x: 100, y: 115)))
        #expect(catcher.route(changed, window: window, at: CGPoint(x: 100, y: 115)))
    }

    /// A root that draws its own overlay (as SwiftUI draws a toast): a click on the overlay
    /// lands on the root itself.
    final class DrawingRoot: NSView {
        var overlay = CGRect.zero
        override func hitTest(_ point: NSPoint) -> NSView? {
            overlay.contains(convert(point, from: superview)) ? self : super.hitTest(point)
        }
    }

    @Test func anOverlayTheWindowDrawsItselfCoversTheRow() {
        let catcher = SwipeCatcherView()
        catcher.addMonitor = { _, _ in "token" }
        catcher.removeMonitor = { _ in }
        catcher.receive = { $0.phase != .began }
        let (window, root) = Self.feedWindow(catcher)
        defer { window.close() }
        let drawing = DrawingRoot(frame: root.frame)
        let feed = root.subviews
        feed.forEach { $0.removeFromSuperview() }
        feed.forEach(drawing.addSubview)
        window.contentView = drawing
        drawing.overlay = CGRect(x: 200, y: 100, width: 200, height: 40)
        let began = SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0)
        let changed = SwipeEvent(phase: .changed, dx: 30, dy: 0, time: 0.1)
        _ = catcher.route(began, window: window, at: CGPoint(x: 300, y: 115))
        #expect(!catcher.route(changed, window: window, at: CGPoint(x: 300, y: 115)))
        _ = catcher.route(began, window: window, at: CGPoint(x: 100, y: 115))
        #expect(catcher.route(changed, window: window, at: CGPoint(x: 100, y: 115)))
    }

    @Test func aDismissalOutlivesTheFeedThatHeldIt() {
        let model = makeModel()
        weak var gone: SuggestionsStore?
        do {
            // A project page's feed, replaced while the Undo toast shows.
            let store = SuggestionsStore(projectPath: ProjectFixtures.path)
            store.apply(items: [S.env], more: 0, mutes: [])
            model.swipeDismissSuggestion(S.env.id, in: store)
            #expect(store.rows.isEmpty && model.toast?.canUndo == true)
            gone = store
        }
        #expect(gone != nil, "the toast keeps the feed while it shows")
        model.dismissToast()
        #expect(sent.all == [.dismissSuggestion(id: S.env.id)])
        #expect(gone == nil, "and lets it go after")
    }

    @Test func undoReachesAFeedTheToastOutlived() {
        let model = makeModel()
        weak var gone: SuggestionsStore?
        do {
            let store = SuggestionsStore(projectPath: ProjectFixtures.path)
            store.apply(items: [S.env], more: 0, mutes: [])
            model.swipeDismissSuggestion(S.env.id, in: store)
            gone = store
        }
        model.undoToast()
        #expect(sent.all.isEmpty)
        #expect(gone == nil)
    }

    @Test func theDefaultMonitorIsAppKitsAndIsRemovedWithTheRow() {
        let catcher = SwipeCatcherView()
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(catcher)
        #expect(catcher.hasMonitor)
        catcher.removeFromSuperview()
        #expect(!catcher.hasMonitor)
        let representable = SwipeCatcher(receive: { _ in true })
        let host = NSHostingView(rootView: representable.frame(width: 100, height: 40))
        host.frame = CGRect(x: 0, y: 0, width: 100, height: 40)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width >= 0)
    }

    // MARK: Snapshots

    @Test func theMidSwipeHintsShowBothWays() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.ideaItem, S.npm], more: 0, mutes: []))
        func midSwipe(_ item: Suggestion, by distance: CGFloat) -> SwipeTracker {
            let tracker = SwipeTracker()
            let view = row(model, item, tracker: tracker)
            _ = view.receive(SwipeEvent(phase: .began, dx: 0, dy: 0, time: 0))
            _ = view.receive(SwipeEvent(phase: .changed, dx: distance, dy: 0, time: 0.2))
            return tracker
        }
        let opening = midSwipe(S.ideaItem, by: 50)
        let dismissing = midSwipe(S.npm, by: -170)
        #expect(opening.armed == nil && dismissing.armed == .dismiss)
        let canvas = Canvas(alignment: .top) {
            VStack(spacing: Metrics.xxs) {
                row(model, S.ideaItem, tracker: opening)
                row(model, S.npm, tracker: dismissing)
            }
            .frame(width: 460)
        }
        assertAppearances(of: canvas, size: CGSize(width: 520, height: 200), named: "suggestions-swipe")
        let armedOpen = midSwipe(S.ideaItem, by: 170)
        let peek = midSwipe(S.npm, by: -40)
        let second = Canvas(alignment: .top) {
            VStack(spacing: Metrics.xxs) {
                row(model, S.ideaItem, tracker: armedOpen)
                row(model, S.npm, tracker: peek)
            }
            .frame(width: 460)
        }
        assertAppearances(of: second, size: CGSize(width: 520, height: 200), named: "suggestions-swipe-armed")
    }
}
