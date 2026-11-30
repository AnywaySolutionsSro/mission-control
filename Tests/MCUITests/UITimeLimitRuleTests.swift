import Foundation
import Testing

/// testing.md, "Time limits are hang guards": a `.timeLimit` also counts the time a test
/// waits for the main actor, and a whole-target run keeps it busy for minutes. So every
/// limit in this target is 15 minutes; a test-level limit narrower than its suite's wins
/// and times out a test that never hung. This reads the target's sources and holds them to it.
@Suite(.timeLimit(.minutes(15))) struct UITimeLimitRuleTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    static let minutes = 15
    /// Documented exceptions (testing.md, "Soak"): file name and its limit in minutes.
    static let exceptions = ["ClientSoakTests.swift": 10]

    /// Every `.timeLimit(.minutes(n))` in `text`, as its `n`.
    static func limits(in text: String) -> [Int] {
        text.matches(of: /timeLimit\(\.minutes\((\d+)\)\)/).compactMap { Int($0.output.1) }
    }

    @Test func theScanReadsEveryLimit() {
        // Interpolated, so this file's own text holds no narrow limit for the scan to find.
        let narrow = 1
        #expect(Self.limits(in: "@Suite(.timeLimit(.minutes(15))) @Test(.timeLimit(.minutes(\(narrow))))") == [15, 1])
        #expect(Self.limits(in: "no limit here").isEmpty)
    }

    @Test func everyLimitInTheTargetIsFifteenMinutes() throws {
        let files = try #require(FileManager.default.enumerator(at: Self.folder, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 100, "the target's sources were not found")
        var wrong: [String] = []
        for file in files {
            let allowed = Self.exceptions[file.lastPathComponent] ?? Self.minutes
            let text = try String(contentsOf: file, encoding: .utf8)
            for limit in Self.limits(in: text) where limit != allowed {
                wrong.append("\(file.lastPathComponent): \(limit) min")
            }
        }
        #expect(wrong.isEmpty, "MCUITests limits must be \(Self.minutes) minutes: \(wrong)")
    }
}
