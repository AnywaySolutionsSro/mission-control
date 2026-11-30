import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// LAY1 with FEEL1's motion: hiding or showing the Supervisor page's goals column moves the
/// thread's leading edge a little on each frame; while it moves the thread's messages keep
/// their text width (one content height) and rewrap once when it settles. Under Reduce Motion
/// the column simply goes; a resize past the threshold is not animated.
@MainActor
@Suite(.serialized)
struct SupervisorColumnMotionTests {
    /// Wide enough for the goals column, narrow enough that the thread's messages are under
    /// their 760 pt cap until the column goes (so they rewrap).
    static let size = CGSize(width: 1_350, height: 900)
    static let paragraph = String(repeating: "The supervisor's long answer wraps again at every width it is given. ", count: 6)

    /// The page with a thread far taller than the window.
    static func model() -> AppModel {
        let (model, _) = SupervisorPageFixtures.page()
        let thread = (0..<30).map { SupervisorPanelFixtures.global(10 + $0, .supervisor, "Answer \($0). " + paragraph) }
        model.apply(.supervisorThread(thread))
        model.cancelSupervisorComposer(isDocked: true)
        return model
    }

    static func window(_ model: AppModel, reduceMotion: Bool = false) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: SupervisorPage(model: model)
                .environment(\._accessibilityReduceMotion, reduceMotion)
                .frame(width: size.width, height: size.height))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// One drawn frame: the thread's leading edge and its content's height.
    struct Sample: Equatable {
        let minX: CGFloat
        let contentHeight: CGFloat
    }

    /// The thread's scroll view: the one with the tall content.
    static func thread(in window: NSWindow) -> NSScrollView? {
        PanelMotionTests.all(NSScrollView.self, in: window.contentView).first { ($0.documentView?.frame.height ?? 0) > 3_000 }
    }

    static func sample(_ window: NSWindow) -> Sample? {
        window.contentView?.layoutSubtreeIfNeeded()
        guard let scroll = thread(in: window) else { return nil }
        return Sample(minX: scroll.convert(scroll.bounds, to: nil).minX, contentHeight: scroll.documentView?.frame.height ?? 0)
    }

    /// Every distinct frame until the window holds still.
    static func frames(_ window: NSWindow) async -> [Sample] {
        var frames: [Sample] = []
        var still = 0
        _ = await eventually {
            guard let next = sample(window) else { return false }
            if next == frames.last {
                still += 1
            } else {
                frames.append(next)
                still = 0
            }
            return still >= 40
        }
        return frames
    }

    static func ready(_ window: NSWindow) async throws -> Sample {
        #expect(await eventually { sample(window) != nil })
        _ = await frames(window)
        return try #require(sample(window))
    }

    @Test(.timeLimit(.minutes(15))) func hidingTheGoalsMovesTheThreadAndRewrapsItOnce() async throws {
        let model = Self.model()
        let window = Self.window(model)
        defer { window.close() }
        let start = try await Self.ready(window)
        let scroll = try #require(Self.thread(in: window))

        #expect(model.toggleGoalsColumn())
        let frames = await Self.frames(window)
        let end = try #require(frames.last)
        // The edge travelled left (the messages are centred once capped, so less than the
        // column's width), through frames in between.
        #expect(start.minX - end.minX > 100)
        let between = Set(frames.map(\.minX).filter { abs($0 - start.minX) > 0.5 && abs($0 - end.minX) > 0.5 })
        #expect(between.count >= 2, "frames in between: \(frames.map(\.minX))")
        // While it moved the messages kept the start's width: one height; then one rewrap.
        let moving = frames.filter { abs($0.minX - end.minX) > 1 }
        #expect(moving.allSatisfy { $0.contentHeight == start.contentHeight })
        #expect(await eventually { (Self.sample(window)?.contentHeight ?? .infinity) < start.contentHeight })
        // The same scroll view all along.
        #expect(Self.thread(in: window) === scroll)

        // Back: it narrows, so it takes its end width on the first frame and holds it.
        let hidden = try #require(Self.sample(window))
        #expect(model.toggleGoalsColumn())
        let back = await Self.frames(window)
        let narrowing = back.filter { abs($0.minX - start.minX) > 1 }
        #expect(narrowing.count >= 2 && narrowing.dropFirst().allSatisfy { $0.contentHeight == narrowing[1].contentHeight })
        #expect(await eventually { abs((Self.sample(window)?.minX ?? 0) - start.minX) < 1 })
        #expect((Self.sample(window)?.contentHeight ?? 0) > hidden.contentHeight)
    }

    @Test(.timeLimit(.minutes(15))) func underReduceMotionTheColumnSimplyGoes() async throws {
        let model = Self.model()
        let window = Self.window(model, reduceMotion: true)
        defer { window.close() }
        let start = try await Self.ready(window)
        #expect(model.toggleGoalsColumn())
        let frames = await Self.frames(window)
        let end = try #require(frames.last)
        let between = frames.map(\.minX).filter { abs($0 - start.minX) > 0.5 && abs($0 - end.minX) > 0.5 }
        #expect(between.isEmpty, "no frames in between: \(frames.map(\.minX))")
        #expect(start.minX - end.minX > 100)
    }

    @Test(.timeLimit(.minutes(15))) func theOverlaysStopAboveTheComposer() async throws {
        let model = Self.model()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 820), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(
            rootView: SupervisorPage(model: model).environment(\._accessibilityReduceMotion, true).frame(width: 900, height: 820))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(await eventually { model.supervisorPage.width == 900 })
        #expect(model.toggleGoalsColumn() && model.toggleFeedColumn())
        let views = { PanelMotionTests.all(NSScrollView.self, in: window.contentView) }
        let composer = { PanelMotionTests.all(ComposerTextView.self, in: window.contentView).first }
        // The feed's scroll view (its column's width) and the goals' (theirs), over the thread.
        let overlay = { (width: CGFloat) in views().first { abs($0.frame.width - width) < 2 } }
        #expect(await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            return overlay(SupervisorPageLayout.feedWidth) != nil && overlay(SupervisorPageLayout.goalsWidth) != nil && composer() != nil
        })
        let field = try #require(composer())
        // Window coordinates grow upwards: each overlay's bottom is above the composer's top.
        let fieldBox = try #require(field.enclosingScrollView ?? field.superview).convert(
            (field.enclosingScrollView ?? field.superview)!.bounds, to: nil)
        for width in [SupervisorPageLayout.feedWidth, SupervisorPageLayout.goalsWidth] {
            let scroll = try #require(overlay(width))
            let box = scroll.convert(scroll.bounds, to: nil)
            #expect(box.minY >= fieldBox.maxY, "overlay \(box) covers the composer \(fieldBox)")
        }
    }

    @Test func aResizeIsNotAnimatedAndAToggleIs() {
        typealias C = SupervisorPageColumns.GoalsChange
        #expect(SupervisorPageColumns.goalsAnimation(C(open: true, width: 1_400), C(open: false, width: 1_200), reduceMotion: false) == nil)
        #expect(
            SupervisorPageColumns.goalsAnimation(C(open: true, width: 1_400), C(open: false, width: 1_400), reduceMotion: false)
                == PanelMotion.animation(reduceMotion: false))
        #expect(SupervisorPageColumns.goalsAnimation(C(open: true, width: 1_400), C(open: false, width: 1_400), reduceMotion: true) == nil)
    }
}
