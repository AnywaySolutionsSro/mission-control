import AppKit
import Foundation
import Testing

/// testing.md, "Test windows": no test window shows on the owner's screen, and each one is
/// closed when its test ends. This reads the target's sources and holds them to it, and checks
/// what a `TestWindow` is.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct TestWindowRuleTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    /// Built from parts, so this file's own text holds no window construction for the scan to find.
    static let plain = "NS" + "Window("
    static let made = "Test" + "Window("

    static func sources() throws -> [(name: String, text: String)] {
        try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    @Test func everyWindowATestMakesIsATestWindowClosedWithItsTest() throws {
        let files = try Self.sources()
        #expect(files.count > 100, "the target's sources were not found")
        let plain = files.filter { $0.name != "TestWindows.swift" && $0.text.contains(Self.plain) }.map(\.name)
        #expect(plain.isEmpty, "make a TestWindow, not a plain window: \(plain)")
        let unowned = files.filter { $0.text.contains(Self.made) && !$0.text.contains(".testWindows") }.map(\.name)
        #expect(unowned.isEmpty, "mark the suites that make test windows `.testWindows`: \(unowned)")
    }

    @Test func aTestWindowStaysOffEveryScreenAndInvisible() {
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        #expect(window.alphaValue == 0 && window.ignoresMouseEvents && !window.hasShadow)
        window.alphaValue = 1
        #expect(window.alphaValue == 0)
        #expect(window.frame.origin == TestWindow.offscreen)
        #expect(!NSScreen.screens.contains { $0.frame.intersects(window.frame) })
        #expect(window.isKeyWindow || !NSApp.isActive, "it still takes the keyboard inside the process")
    }

    struct Failure: Error {}

    @Test func theWindowsOfATestAreClosedWhenItEndsPassedOrFailed() async throws {
        var made: [TestWindow] = []
        func make() {
            let window = TestWindow(
                contentRect: CGRect(x: 0, y: 0, width: 50, height: 50), styleMask: [], backing: .buffered, defer: true)
            window.orderFront(nil)
            made.append(window)
        }
        try await TestWindowsTrait.scoped {
            make()
            #expect(made.last?.isVisible == true)
        }
        await #expect(throws: Failure.self) {
            try await TestWindowsTrait.scoped {
                make()
                throw Failure()
            }
        }
        #expect(made.count == 2 && made.allSatisfy { !$0.isVisible })
        // Made outside any test's scope, a window is still a test window, only not closed for it.
        make()
        #expect(TestWindows.owner == nil && made.last?.alphaValue == 0)
        made.last?.close()
    }

    @Test func testsWithWindowsTakeTurns() async throws {
        let order = Order()
        async let first: Void = TestWindowsTrait.scoped(takingTurn: true) {
            order.log.append("first in")
            await Task.yield()
            await Task.yield()
            order.log.append("first out")
        }
        async let second: Void = TestWindowsTrait.scoped(takingTurn: true) {
            order.log.append("second in")
            order.log.append("second out")
        }
        _ = try await (first, second)
        #expect(order.log == ["first in", "first out", "second in", "second out"]
            || order.log == ["second in", "second out", "first in", "first out"])
    }

    @MainActor final class Order {
        var log: [String] = []
    }
}
