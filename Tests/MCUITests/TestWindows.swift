import AppKit
import Testing

/// The only real window a test in this target makes (`NSWindow(` anywhere else fails
/// `TestWindowRuleTests`).
///
/// It never shows on the owner's screen: it is fully transparent, lets every mouse event through,
/// sits far below and left of every screen and is never moved back onto one, casts no shadow,
/// plays no ordering animation, and stays out of the window cycle and Mission Control. It still
/// orders in, becomes key and main inside the test process, and keeps a first responder, so
/// focus and keyboard tests work as in a shown window. The test process is never activated, so
/// it is never the key window of the system.
///
/// A window made inside a test of a suite marked `.testWindows` belongs to that test and is
/// closed when the test ends, passed or failed (`TestWindowsTrait`).
final class TestWindow: NSWindow {
    /// Where every test window's content goes: a corner no screen reaches.
    static let offscreen = CGPoint(x: -12_000, y: -12_000)

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(
            contentRect: NSRect(origin: Self.offscreen, size: contentRect.size), styleMask: style, backing: backing,
            defer: flag)
        isReleasedWhenClosed = false
        alphaValue = 0
        ignoresMouseEvents = true
        hasShadow = false
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        isExcludedFromWindowsMenu = true
        TestWindows.adopt(self)
    }

    /// Never pulled back onto a screen when it orders in, titled or not.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// Whatever frame it is given (by a test, or by AppKit placing a window that orders in),
    /// only the size is taken: it stays in the corner no screen reaches.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(NSRect(origin: Self.offscreen, size: frameRect.size), display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(NSRect(origin: Self.offscreen, size: frameRect.size), display: displayFlag, animate: false)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(Self.offscreen)
    }

    override func setFrameTopLeftPoint(_ point: NSPoint) {
        super.setFrameOrigin(Self.offscreen)
    }

    /// AppKit moves a window that would order in off every screen back onto one; this puts
    /// it back in its corner once it is in.
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        super.setFrameOrigin(Self.offscreen)
    }

    override func center() {
        super.setFrameOrigin(Self.offscreen)
    }

    /// Kept transparent even if a view asks for more.
    override var alphaValue: CGFloat {
        get { super.alphaValue }
        set { super.alphaValue = 0 }
    }
}

/// Which test owns the windows made now, and closing them when it ends.
@MainActor
enum TestWindows {
    /// The windows of one running test.
    final class Owner: @unchecked Sendable {
        @MainActor var windows: [TestWindow] = []
    }

    @TaskLocal static var owner: Owner?

    static func adopt(_ window: TestWindow) {
        owner?.windows.append(window)
    }

    /// Orders out and closes every window `owner` holds, and lets them go.
    static func close(_ owner: Owner) {
        for window in owner.windows {
            window.orderOut(nil)
            window.close()
        }
        owner.windows = []
    }
}

/// One test with windows at a time. Each test window orders in and becomes key; two tests
/// running side by side took the key window from each other, and SwiftUI then moved the
/// keyboard of the one that got it back (`OpenIdeaWindowTests` failed loaded gates this way).
@MainActor
final class WindowTurn {
    static let shared = WindowTurn()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Waits until no other test holds the turn, in the order asked.
    func take() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the turn to the next test waiting, if any.
    func give() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// For a suite or a test that makes `TestWindow`s: each of its tests runs alone among the
/// tests with windows (`WindowTurn`), and the windows it made are closed when it ends, whether
/// it passed, failed or threw.
struct TestWindowsTrait: SuiteTrait, TestTrait, TestScoping {
    let isRecursive = true

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await Self.scoped(takingTurn: !test.isSuite) { try await function() }
    }

    /// Runs `body` as the owner of the windows it makes, and closes them when it ends. With
    /// `takingTurn`, it first waits for the window turn and gives it back after closing.
    @MainActor
    static func scoped(takingTurn: Bool = false, _ body: @MainActor () async throws -> Void) async throws {
        if takingTurn { await WindowTurn.shared.take() }
        defer { if takingTurn { WindowTurn.shared.give() } }
        let owner = TestWindows.Owner()
        try await TestWindows.$owner.withValue(owner) {
            do {
                try await body()
            } catch {
                TestWindows.close(owner)
                throw error
            }
            TestWindows.close(owner)
        }
    }
}

extension Trait where Self == TestWindowsTrait {
    static var testWindows: Self { Self() }
}
