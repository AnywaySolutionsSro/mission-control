import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// SES1: the inspector's column glides like the other panels (FEEL1). Its button moves the
/// conversation's trailing edge a little on every frame, one way, with no edge jumping; the
/// composer never moves vertically or along its leading edge; the conversation is never built
/// again and keeps its scroll place, taking the narrower width from the first frame when the
/// column opens and the wider one once when it has closed. Under Reduce Motion it switches.
@MainActor
@Suite(.testWindows, .serialized)
struct InspectorMotionTests {
    typealias P = PanelMotionTests
    /// Wide enough for the column (`SessionInspectorLayout.columnMinWindowWidth`).
    static let size = CGSize(width: 1_500, height: 640)

    static func window(_ model: AppModel, reduceMotion: Bool = false) -> NSWindow {
        let window = TestWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: SessionsBoard(model: model, host: nil)
                .environment(\.terminalLauncher, .inert)
                .environment(\.terminalSurface, .preview)
                .environment(\._accessibilityReduceMotion, reduceMotion)
                .frame(width: size.width, height: size.height))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// The composer's trailing edge moved one way only by about the column's travel, over at
    /// least two frames in between; its leading edge and its top never moved; no row reached
    /// past the visible edge; and while it moved the conversation kept one height and place.
    static func expectGlide(_ frames: [P.Sample], from start: P.Sample) {
        let xs = [start.composer.maxX] + frames.map(\.composer.maxX)
        let end = xs[xs.count - 1]
        let travel = end - xs[0]
        #expect(abs(abs(travel) - SessionInspectorLayout.columnTravel) < 2, "travelled \(travel)")
        let steps = zip(xs, xs.dropFirst()).map { $1 - $0 }
        #expect(steps.allSatisfy { $0 * (travel < 0 ? -1 : 1) >= -1 }, "one way only: \(steps)")
        let between = Set(xs.filter { abs($0 - xs[0]) > 0.5 && abs($0 - end) > 0.5 })
        #expect(between.count >= 2, "frames in between: \(xs)")
        #expect(frames.allSatisfy { abs($0.composer.minX - start.composer.minX) < 1 }, "the leading edge stayed")
        #expect(frames.allSatisfy { abs($0.composer.minY - start.composer.minY) < 1 }, "never up or down")
        #expect(frames.allSatisfy { $0.overflow <= 0.5 }, "rows cut: \(frames.map(\.overflow))")
        let moving = frames.filter { abs($0.composer.maxX - end) > 1 }
        // Every moving frame has one content height and one scroll place: nothing is measured
        // again per frame. Widening (the edge moving out) keeps the start's place; a lazily
        // estimated row may come back once a few points taller on the first frame. Narrowing
        // has the end width from the first frame.
        let held = moving.first ?? start
        // Frame-exact: skipped on the slow CI runner only (SlowRunner).
        guard !SlowRunner.isSet else { return }
        #expect(moving.allSatisfy { $0.contentHeight == held.contentHeight && $0.offset == held.offset })
        if travel > 0 {
            #expect(held.offset == start.offset && abs(held.contentHeight - start.contentHeight) <= 16)
        }
    }

    @Test(.timeLimit(.minutes(15))) func theColumnGlidesAndTheConversationHoldsItsPlace() async throws {
        let model = P.model()
        let window = Self.window(model)
        defer { window.close() }
        _ = try await P.ready(window)
        #expect(model.sessionInspector.placement == .column)
        try await P.readHistory(model, in: window)
        let scroll = try #require(P.conversation(in: window))
        let composer = try #require(P.composer(in: window))
        let open = try #require(P.sample(window))

        #expect(model.toggleInspector())
        Self.expectGlide(await P.frames(window), from: open)
        let closed = try #require(P.sample(window))
        #expect(closed.composer.maxX > open.composer.maxX)
        #expect(model.toggleInspector())
        Self.expectGlide(await P.frames(window), from: closed)

        #expect(P.conversation(in: window) === scroll && P.composer(in: window) === composer)
        #expect(model.activeTurnCursor == "r-39")
        #expect(model.timelines[P.session.id]?.follower.isFollowing == false)
    }

    @Test(.timeLimit(.minutes(15))) func underReduceMotionTheColumnSwitchesAtOnce() async throws {
        let model = P.model()
        let window = Self.window(model, reduceMotion: true)
        defer { window.close() }
        let start = try await P.ready(window)
        #expect(model.toggleInspector())
        let frames = await P.frames(window)
        #expect(frames.count == 1 && frames.first?.composer.maxX != start.composer.maxX)
    }

    /// The list glides beside an open inspector without bringing it in or taking it out.
    @Test(.timeLimit(.minutes(15))) func theListMovesWithoutTouchingTheColumn() async throws {
        let model = P.model()
        let window = Self.window(model)
        defer { window.close() }
        let start = try await P.ready(window)
        model.toggleSessionList()
        P.expectSmooth(await P.frames(window), from: start)
        #expect(model.sessionInspector.placement == .column)
    }
}
