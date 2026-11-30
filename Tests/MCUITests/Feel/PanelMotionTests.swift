import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// FEEL1: the side panels open and close without touching the conversation. The sessions
/// list (its header button) and the sidebar's "Keep sidebar open" move the open session by
/// a slide, never by a width that changes on every frame: the session view is never built
/// again, its conversation keeps its scroll place and its follow state, and its size takes
/// only the two end values.
@MainActor
@Suite(.serialized)
struct PanelMotionTests {
    typealias F = TimelineFixtures
    static let session = Fixtures.session("s-c333", project: "atelier", status: .working, age: 10, task: "Long read")
    static let size = CGSize(width: 1_200, height: 760)

    /// One open session with a conversation far longer than the window.
    static func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [session], pending: [])))
        model.openLiveView(sessionId: session.id)
        let items = (0..<120).map { F.assistant("r-\($0)", TimeInterval($0), "Line \($0) of the long read.") }
        model.apply(.timeline(sessionId: session.id, items: items, reset: true))
        return model
    }

    static func window(_ view: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: view
                .environment(\.terminalLauncher, .inert)
                .environment(\.terminalSurface, .preview)
                .frame(width: size.width, height: size.height))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    static func all<View: NSView>(_ type: View.Type, in view: NSView?) -> [View] {
        guard let view else { return [] }
        return ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    /// The conversation's scroll view: the tallest one (the sessions list's is shorter).
    static func conversation(in window: NSWindow) -> NSScrollView? {
        all(NSScrollView.self, in: window.contentView)
            .filter { $0.documentView.map { $0.frame.height > 2_000 } ?? false }
            .first
    }

    /// The pieces that would be made again if the session view were rebuilt.
    struct Seen: Equatable {
        let scroll: ObjectIdentifier
        let composer: ObjectIdentifier?
        let offset: CGFloat
    }

    static func seen(_ window: NSWindow) throws -> Seen {
        let scroll = try #require(conversation(in: window))
        return Seen(
            scroll: ObjectIdentifier(scroll),
            composer: all(ComposerTextView.self, in: window.contentView).first.map(ObjectIdentifier.init),
            offset: scroll.contentView.bounds.origin.y)
    }

    /// Reading history the way the app names a row in the list's `ScrollPosition`: the turn
    /// cursor (`k`) moved far up, which also stops following. (A synthetic scroll of the clip
    /// view moves the offset without telling SwiftUI's position, see `StreamingViewTests`.)
    static func readHistory(_ model: AppModel, in window: NSWindow) async throws {
        model.moveTurnCursor(by: -1)
        model.moveTurnCursor(by: -60)
        #expect(model.activeTurnCursor == "r-59")
        let scroll = try #require(conversation(in: window))
        let bottom = { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height }
        #expect(await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            return scroll.contentView.bounds.origin.y < bottom() - 1_000
        })
        #expect(await settled(scroll, in: window))
    }

    /// Waits for the scroll offset to hold still for a few turns (a cursor scroll may still
    /// be easing on a loaded machine), by a condition, not a fixed time.
    static func settled(_ scroll: NSScrollView, in window: NSWindow) async -> Bool {
        var last = CGFloat.nan
        var still = 0
        return await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            let offset = scroll.contentView.bounds.origin.y
            still = offset == last ? still + 1 : 0
            last = offset
            return still >= 10
        }
    }

    /// Runs the main loop for `time`, sampling the conversation's size on every turn, so an
    /// animation that resized it frame by frame would show its intermediate sizes.
    static func sizes(in window: NSWindow, for time: Duration = .milliseconds(600)) async -> [CGSize] {
        var sizes: [CGSize] = []
        let end = ContinuousClock.now + time
        while ContinuousClock.now < end {
            window.contentView?.layoutSubtreeIfNeeded()
            if let scroll = conversation(in: window) {
                if !sizes.contains(scroll.frame.size) {
                    sizes.append(scroll.frame.size)
                }
            }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return sizes
    }

    // MARK: The sessions list

    @Test(.timeLimit(.minutes(15))) func hidingAndShowingTheListKeepsTheReadingPlace() async throws {
        let model = Self.model()
        let window = Self.window(SessionsBoard(model: model, host: nil))
        defer { window.close() }
        #expect(await eventually { Self.conversation(in: window) != nil })
        try await Self.readHistory(model, in: window)
        let before = try Self.seen(window)
        #expect(model.timelines[Self.session.id]?.follower.isFollowing == false)

        model.toggleSessionList()
        let hidden = await Self.sizes(in: window)
        let whileHidden = try Self.seen(window)
        model.toggleSessionList()
        let shown = await Self.sizes(in: window)
        let after = try Self.seen(window)

        // Never built again: the same scroll view and composer, still reading, same place.
        #expect(whileHidden == before)
        #expect(after == before)
        #expect(model.activeTurnCursor == "r-59")
        #expect(model.timelines[Self.session.id]?.follower.isFollowing == false)
        // Only the end sizes: no width in between.
        #expect(hidden.count == 1 && shown.count == 1)
        #expect(hidden != shown)
    }

    @Test(.timeLimit(.minutes(15))) func aFollowedConversationStaysFollowedAcrossTheList() async throws {
        let model = Self.model()
        let window = Self.window(SessionsBoard(model: model, host: nil))
        defer { window.close() }
        #expect(await eventually { Self.conversation(in: window) != nil })
        let before = try Self.seen(window)
        model.toggleSessionList()
        _ = await Self.sizes(in: window, for: .milliseconds(300))
        model.toggleSessionList()
        _ = await Self.sizes(in: window, for: .milliseconds(300))
        #expect(try Self.seen(window).scroll == before.scroll)
        #expect(model.timelines[Self.session.id]?.follower.isFollowing == true)
        let scroll = try #require(Self.conversation(in: window))
        let bottom = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
        #expect(abs(scroll.contentView.bounds.origin.y - bottom) <= TailFollower.followDistance)
    }

    // MARK: Keep sidebar open

    @Test(.timeLimit(.minutes(15))) func pinningTheSidebarSlidesTheSessionWithoutResizingItFrameByFrame() async throws {
        let model = Self.model()
        let layout = SidebarLayout(isPinned: true, delays: SidebarLayout.Delays(enter: .zero, exit: .zero))
        let window = Self.window(RootView(model: model, terminalHost: nil, sidebar: layout))
        defer { window.close() }
        #expect(await eventually { Self.conversation(in: window) != nil })
        try await Self.readHistory(model, in: window)
        let before = try Self.seen(window)

        layout.setPinned(false)
        let unpinned = await Self.sizes(in: window)
        layout.setPinned(true)
        let pinned = await Self.sizes(in: window)

        #expect(unpinned.count == 1 && pinned.count == 1)
        #expect(unpinned != pinned)
        #expect(try Self.seen(window) == before)
        #expect(model.timelines[Self.session.id]?.follower.isFollowing == false)
    }
}

/// The slide's arithmetic (`SlideIntoPlace`): only the drawn offset changes between the
/// two places, and it is zero at rest.
struct SlideIntoPlaceTests {
    static let delta = CGSize(width: 300, height: 80)

    @Test func atRestTheViewIsDrawnWhereItIsLaidOut() {
        #expect(SlideIntoPlace.offset(progress: 1, delta: Self.delta, isOpen: true) == .zero)
        #expect(SlideIntoPlace.offset(progress: 0, delta: Self.delta, isOpen: false) == .zero)
    }

    /// Opening: laid out at the open place at once, drawn from the closed one; closing,
    /// the reverse. Every value in between is an offset, never another layout.
    @Test func betweenThePlacesOnlyTheOffsetMoves() {
        for step in 0...10 {
            let progress = CGFloat(step) / 10
            let opening = SlideIntoPlace.offset(progress: progress, delta: Self.delta, isOpen: true)
            let closing = SlideIntoPlace.offset(progress: progress, delta: Self.delta, isOpen: false)
            // Drawn place = layout place + offset; both directions agree on where it is drawn.
            #expect(opening.width + Self.delta.width == closing.width)
            #expect(opening.height + Self.delta.height == closing.height)
            #expect(closing == CGSize(width: Self.delta.width * progress, height: Self.delta.height * progress))
        }
    }

    @MainActor @Test func theModifierStartsAtItsPlaceAndAnimatesOnlyItsProgress() {
        var slide = SlideIntoPlace(isOpen: true, delta: Self.delta)
        #expect(slide.animatableData == 1)
        slide.animatableData = 0.25
        #expect(slide.progress == 0.25 && slide.delta == Self.delta && slide.isOpen)
        #expect(SlideIntoPlace(isOpen: false, delta: Self.delta).animatableData == 0)
    }

    @MainActor @Test func theTravelsMatchTheLayouts() {
        #expect(RootView.slotTravel == CGSize(width: Metrics.sidebarWidth - Metrics.sidebarRailWidth, height: 0))
        let inset = Metrics.contentInset - SessionsBoard.sessionInset
        #expect(SessionsBoard.sessionTravel(headerHeight: 70) == CGSize(
            width: inset + Metrics.sessionListWidth + SessionsBoard.listGap, height: inset + 70))
    }
}
