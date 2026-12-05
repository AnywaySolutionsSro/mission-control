import AppKit
import Foundation
import Testing
@testable import MCUI

/// LOOP1: the benchmark's window, scroll view, scroll events and files.
@MainActor
@Suite(.testWindows, .serialized)
struct BenchmarkWindowTests {
    /// A window holding a short scroll view and a tall one (the conversation), side by side.
    static func window(size: CGSize = CGSize(width: 900, height: 600)) -> (TestWindow, NSScrollView) {
        let window = ScreenedTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let root = NSView(frame: CGRect(origin: .zero, size: size))
        let small = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 600))
        small.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 2_000))
        let empty = NSScrollView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        let big = NSScrollView(frame: CGRect(x: 200, y: 0, width: 700, height: 600))
        let document = FlippedView(frame: CGRect(x: 0, y: 0, width: 700, height: 20_000))
        big.documentView = document
        big.contentView.scroll(to: NSPoint(x: 0, y: 10_000))
        root.addSubview(small)
        root.addSubview(NSView(frame: .zero))
        root.addSubview(empty)
        root.addSubview(big)
        window.contentView = root
        window.makeKeyAndOrderFront(nil)
        return (window, big)
    }

    /// A test window that says it is on the main screen (still off every screen): AppKit's
    /// gesture scrolling needs a screen's display clock.
    final class ScreenedTestWindow: TestWindow {
        override var screen: NSScreen? { NSScreen.main }
    }

    /// Scrolls the clip view by the event's delta, as AppKit would: in a test process
    /// AppKit's own scroll handling stops the main run loop, which ends the process.
    static func scrollByHand(_ scrollView: NSScrollView, _ event: NSEvent) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y - event.scrollingDeltaY))
        scrollView.reflectScrolledClipView(clip)
    }

    /// AppKit takes the event; a scroll view in no window does not move, and nothing waits.
    @Test func theWheelGoesToTheScrollView() throws {
        let view = NSScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        ScrollDriver.wheel(view, try #require(ScrollDriver.event(pixels: 5, at: .zero)))
        #expect(view.contentView.bounds.origin == .zero)
    }

    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    static let laptop = BenchmarkScreen(
        name: "Built-in Retina Display", builtIn: true, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
        visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1080), refreshHz: 120)
    static let external = BenchmarkScreen(
        name: "External", builtIn: false, frame: CGRect(x: 1728, y: 0, width: 1920, height: 1200),
        visibleFrame: CGRect(x: 1728, y: 0, width: 1920, height: 1170), refreshHz: 60)

    @Test func theMainWindowIsTheVisibleOneThatCanBeMain() {
        let (window, _) = Self.window()
        let hidden = TestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        defer { hidden.close() }
        #expect(BenchmarkWindow.main(among: [hidden, window]) === window)
        #expect(BenchmarkWindow.main(among: [hidden]) == nil)
    }

    @Test func theScreenIsPicked() {
        #expect(BenchmarkWindow.pick(.current, builtIn: [true, false], current: 1) == 1)
        #expect(BenchmarkWindow.pick(.current, builtIn: [true, false], current: nil) == 0)
        #expect(BenchmarkWindow.pick(.current, builtIn: [], current: nil) == nil)
        #expect(BenchmarkWindow.pick(.builtin, builtIn: [false, true], current: 0) == 1)
        #expect(BenchmarkWindow.pick(.external, builtIn: [true, false], current: 0) == 1)
        #expect(BenchmarkWindow.pick(.external, builtIn: [true], current: 0) == nil)
        #expect(!BenchmarkScreen.isBuiltIn([:]))
        let main = CGMainDisplayID()
        #expect(BenchmarkScreen.isBuiltIn([NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: main)]) == (CGDisplayIsBuiltin(main) != 0))
        for screen in NSScreen.screens {
            #expect(BenchmarkScreen(screen).frame == screen.frame)
        }
    }

    @Test func theWindowMovesToItsScreenAndBack() {
        let (window, _) = Self.window()
        let hold = BenchmarkWindow(window: window)
        let start = window.frame
        #expect(hold.move(to: .external, screens: [Self.laptop]) == nil)
        #expect(hold.move(to: .external, screens: [Self.laptop, Self.external]) == Self.external)
        #expect(window.frame.size == start.size)
        let tiny = BenchmarkScreen(name: "tiny", builtIn: true, frame: CGRect(x: 0, y: 0, width: 500, height: 400),
            visibleFrame: CGRect(x: 0, y: 0, width: 500, height: 400), refreshHz: 60)
        #expect(hold.move(to: .current, screens: [tiny]) == tiny)
        #expect(window.frame.size == CGSize(width: 500, height: 400), "shrunk to fit")
        hold.restore()
        #expect(window.frame == start)
    }

    @Test func theConversationIsTheLargestScrollViewWithMoreToShow() {
        let (window, big) = Self.window()
        let hold = BenchmarkWindow(window: window)
        #expect(hold.conversation() === big)
        window.contentView = nil
        #expect(hold.conversation() == nil)
    }

    @Test func thePointerRestsOnTheConversation() {
        let (window, big) = Self.window()
        let hold = BenchmarkWindow(window: window)
        let rect = BenchmarkWindow.screenRect(of: big)
        let pointer = NSPoint(x: rect.midX, y: rect.midY)
        let around = BenchmarkScreen(name: "around", builtIn: true, frame: rect.insetBy(dx: -3_000, dy: -3_000),
            visibleFrame: rect.insetBy(dx: -3_000, dy: -3_000), refreshHz: 120)
        #expect(hold.bringUnder(pointer: pointer, scrollView: big, screen: around))
        #expect(!hold.bringUnder(pointer: .zero, scrollView: big, screen: around), "the pointer is on another screen")
        #expect(BenchmarkWindow.screenRect(of: NSView(frame: CGRect(x: 1, y: 2, width: 3, height: 4))) == CGRect(x: 1, y: 2, width: 3, height: 4))
    }

    @Test func resizingKeepsTheMinimum() {
        let (window, _) = Self.window()
        window.contentMinSize = CGSize(width: 800, height: 500)
        let hold = BenchmarkWindow(window: window)
        hold.resize(widthBy: -50)
        #expect(window.frame.width == 850)
        hold.resize(widthBy: -500)
        #expect(window.contentRect(forFrameRect: window.frame).width == 800)
        hold.resize(widthBy: 120)
        #expect(window.contentRect(forFrameRect: window.frame).width == 920)
    }

    /// The driver's events are real scroll-wheel events, continuous and in pixels, at the
    /// scroll view's centre, with no gesture phase (which would hand them to AppKit's
    /// concurrent tracking); it counts them and every point the content moves between
    /// sightings. (That they really move a conversation is `BenchmarkRunTests`' whole run.)
    @Test func theDriverSendsPreciseEventsAndCountsTheMovement() throws {
        let (window, big) = Self.window()
        defer { window.close() }
        let driver = ScrollDriver(scrollView: big, deliver: Self.scrollByHand)
        let start = big.contentView.bounds.origin.y
        for _ in 0..<3 { driver.send(10.4) }
        #expect(driver.events == 3)
        #expect(big.contentView.bounds.origin.y == start - 31, "10, 10 and 11 pixels up (the carry)")
        let before = driver.distance
        big.contentView.scroll(to: NSPoint(x: 0, y: big.contentView.bounds.origin.y - 250))
        driver.look()
        #expect(driver.distance - before == 250)
        let event = try #require(ScrollDriver.event(pixels: 5, at: CGPoint(x: 3, y: 4)))
        #expect(event.type == .scrollWheel && event.hasPreciseScrollingDeltas && event.phase == [] && event.momentumPhase == [])
        #expect(event.scrollingDeltaY == 5)
        #expect(driver.centre.x == BenchmarkWindow.screenRect(of: big).midX)
    }
}

@MainActor
struct BenchmarkOutputTests {
    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mc-bench-\(UUID().uuidString.prefix(8))")
    }

    @Test func theResultAndStatusArePrivateFiles() throws {
        let base = Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var lines: [String] = []
        let output = BenchmarkOutput(directory: base.appendingPathComponent("octopod-loop"), tag: "t1", date: Date(timeIntervalSince1970: 0)) { lines.append($0) }
        #expect(output.timestamp == "1970-01-01T00:00:00Z")
        output.status("scroll")
        var result = BenchmarkResult()
        result.error = "x"
        output.write(result)
        #expect(try String(contentsOf: output.statusURL, encoding: .utf8) == "scroll\n")
        let read = try JSONDecoder().decode(BenchmarkResult.self, from: Data(contentsOf: output.resultURL))
        #expect(read.error == "x")
        #expect(output.resultURL.lastPathComponent == "result-t1.json" && output.statusURL.lastPathComponent == "status-t1.txt")
        #expect(lines == ["benchmark: wrote result-t1.json"])
        let fm = FileManager.default
        #expect(try fm.attributesOfItem(atPath: output.directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try fm.attributesOfItem(atPath: output.resultURL.path)[.posixPermissions] as? Int == 0o600)
        #expect(BenchmarkOutput.folder(home: URL(fileURLWithPath: "/Users/someone")).path == "/Users/someone/octopod-loop")
        #expect(BenchmarkOutput.timeTag(Date(timeIntervalSince1970: 0)) == "19700101-000000")
        let untagged = BenchmarkOutput(directory: base, tag: nil, date: Date(timeIntervalSince1970: 60)) { _ in }
        #expect(untagged.tag == "19700101-000100")
    }

    @Test func aLinkOrAFileInTheWayIsRefused() throws {
        let base = Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let elsewhere = base.appendingPathComponent("elsewhere.json")
        try Data("keep".utf8).write(to: elsewhere)
        let folder = base.appendingPathComponent("loop")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("result-t.json"), withDestinationURL: elsewhere)
        var lines: [String] = []
        BenchmarkOutput(directory: folder, tag: "t", date: Date()) { lines.append($0) }.write(BenchmarkResult())
        #expect(try String(contentsOf: elsewhere, encoding: .utf8) == "keep")
        #expect(lines.first?.hasPrefix("benchmark: could not write") == true)

        let file = base.appendingPathComponent("plain")
        try Data().write(to: file)
        #expect(throws: (any Error).self) { try BenchmarkOutput.prepare(file) }
        #expect(throws: (any Error).self) { try BenchmarkOutput.prepare(base.appendingPathComponent("no/such/folder")) }
        let linked = base.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: folder)
        #expect(throws: (any Error).self) { try BenchmarkOutput.prepare(linked) }
        #expect(throws: (any Error).self) { try BenchmarkOutput.write(Data(), to: "/nonexistent/x/y") }
    }
}
