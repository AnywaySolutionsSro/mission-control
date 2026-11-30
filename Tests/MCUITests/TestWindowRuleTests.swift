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

    /// A top-level declaration of a source file: its name, the attributes just above it, and
    /// its text up to the next one.
    struct Declaration {
        let name: String
        let attributes: String
        let text: String
    }

    /// A declaration's first line: attributes on the same line (`@Suite(…) struct X`), then
    /// access and other modifiers, the kind and the name.
    static let header =
        /^((?:@.*?\s+)?)(?:(?:public|private|fileprivate|internal|package|final|open)\s+)*(?:class|struct|enum|actor|extension)\s+(\w+)/

    static func declarations(in source: String) -> [Declaration] {
        let lines = source.components(separatedBy: "\n")
        let starts = lines.indices.filter { lines[$0].firstMatch(of: header) != nil }
        return starts.enumerated().map { position, start in
            var first = start
            while first > 0, lines[first - 1].hasPrefix("@") { first -= 1 }
            var end = position + 1 < starts.count ? starts[position + 1] : lines.count
            while end > start + 1, lines[end - 1].hasPrefix("@") { end -= 1 }
            let match = lines[start].firstMatch(of: header)
            let sameLine = match.map { String($0.output.1).trimmingCharacters(in: .whitespaces) } ?? ""
            let above = lines[first..<start].joined(separator: "\n")
            return Declaration(
                name: match.map { String($0.output.2) } ?? "",
                attributes: [above, sameLine].filter { !$0.isEmpty }.joined(separator: "\n"),
                text: lines[start..<end].joined(separator: "\n"))
        }
    }

    /// What in `declaration` makes test windows without being marked `.testWindows`: the suite
    /// is marked, or else every test that makes one is, and nothing outside its tests makes one.
    static func unmarked(_ declaration: Declaration) -> [String] {
        guard declaration.text.contains(made), !declaration.attributes.contains(".testWindows") else { return [] }
        let parts = declaration.text.components(separatedBy: "@Test")
        var found: [String] = []
        if parts[0].contains(made) { found.append("\(declaration.name) (outside its tests)") }
        for part in parts.dropFirst() where part.contains(made) {
            let attribute = part.prefix { $0 != "\n" }
            if !attribute.contains(".testWindows") {
                let test = part.firstMatch(of: /func (\w+)/).map { String($0.output.1) } ?? "?"
                found.append("\(declaration.name).\(test)")
            }
        }
        return found
    }

    @Test func theScanReadsSuitesAndTests() {
        let source = """
            @MainActor
            @Suite(.testWindows)
            struct Marked {
                func window() -> NSWindow { \(Self.made)) }
            }

            struct ByTest {
                @Test(.testWindows) func one() { _ = \(Self.made)) }
                @Test func two() { _ = \(Self.made)) }
                @Test func three() {}
            }

            struct Helper {
                func window() -> NSWindow { \(Self.made)) }
                @Test(.testWindows) func four() {}
            }
            """
        let found = Self.declarations(in: source)
        #expect(found.map(\.name) == ["Marked", "ByTest", "Helper"])
        #expect(found[0].attributes == "@MainActor\n@Suite(.testWindows)")
        #expect(found.flatMap(Self.unmarked) == ["ByTest.two", "Helper (outside its tests)"])
        // Attributes on the declaration's own line, and modifiers before its kind.
        let oneLine = """
            @MainActor @Suite(.testWindows, .timeLimit(.minutes(15))) struct SameLine {
                @Test func one() { _ = \(Self.made)) }
            }
            private final class Private {
                @Test func two() { _ = \(Self.made)) }
            }
            @Suite(.serialized) public struct Public {
                @Test(.testWindows) func three() { _ = \(Self.made)) }
            }
            """
        let parsed = Self.declarations(in: oneLine)
        #expect(parsed.map(\.name) == ["SameLine", "Private", "Public"])
        #expect(parsed[0].attributes == "@MainActor @Suite(.testWindows, .timeLimit(.minutes(15)))")
        #expect(parsed.flatMap(Self.unmarked) == ["Private.two"])
    }

    @Test func everyWindowATestMakesIsATestWindowClosedWithItsTest() throws {
        let files = try Self.sources()
        #expect(files.count > 100, "the target's sources were not found")
        let plain = files.filter { $0.name != "TestWindows.swift" && $0.text.contains(Self.plain) }.map(\.name)
        #expect(plain.isEmpty, "make a TestWindow, not a plain window: \(plain)")
        let unmarked = files.filter { $0.name != "TestWindows.swift" }
            .flatMap { Self.declarations(in: $0.text) }.flatMap(Self.unmarked)
        #expect(unmarked.isEmpty, "mark the suites or tests that make test windows `.testWindows`: \(unmarked)")
    }

    @Test(.testWindows) func aTestWindowStaysOffEveryScreenAndInvisible() {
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

    @Test(.testWindows) func theWindowsOfATestAreClosedWhenItEndsPassedOrFailed() async throws {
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
        // The test's own scope (`.testWindows`) closes what it makes outside the two above.
        make()
        let owner = try #require(TestWindows.owner)
        #expect(owner.windows.contains { $0 === made.last } && made.last?.alphaValue == 0)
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
