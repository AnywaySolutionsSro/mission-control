import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A temporary home with a `.codex/sessions` tree.
private struct CodexHome {
    let home: URL

    init() throws {
        home = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    var reader: CodexLimitsReader { CodexLimitsReader(home: home.path) }

    @discardableResult
    func write(_ day: String, _ name: String, _ lines: [String], modified: Date = Date()) throws -> URL {
        let folder = home.appendingPathComponent(".codex/sessions/" + day)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Data(lines.joined(separator: "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: home)
    }
}

private func tokenCount(_ used: Double, at stamp: String = "2026-11-28T11:23:24.040Z", extra: String = "") -> String {
    """
    {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":\(used),"window_minutes":10080,"resets_at":1796332812}\(extra),"plan_type":"prolite"}}}
    """
}

struct CodexLimitsReaderTests {
    @Test func readsTheNewestRolloutsLastTokenCount() throws {
        let codex = try CodexHome()
        defer { codex.cleanup() }
        let old = Date(timeIntervalSince1970: 1_790_000_000)
        try codex.write("2026/11/27", "rollout-a.jsonl", [tokenCount(10)], modified: Date())
        try codex.write("2026/11/28", "rollout-b.jsonl", [tokenCount(99)], modified: old)
        try codex.write("2026/11/28", "notes.txt", ["x"])
        try codex.write("2026/xx/28", "rollout-c.jsonl", [tokenCount(1)])
        // A file where a day folder should be is skipped.
        try Data().write(to: codex.home.appendingPathComponent(".codex/sessions/2026/11/29"))
        let limits = try #require(codex.reader.read())
        // The file written to last wins, even in an older day folder.
        #expect(limits.primary?.usedPercent == 10)
        #expect(limits.primary?.windowMinutes == 10_080)
        #expect(limits.primary?.resetsAt == Date(timeIntervalSince1970: 1_796_332_812))
        #expect(limits.secondary == nil)
        #expect(limits.planType == "prolite")
    }

    @Test func linksAndMissingFoldersAreIgnored() throws {
        let codex = try CodexHome()
        defer { codex.cleanup() }
        #expect(codex.reader.read() == nil)
        let target = try codex.write("2026/11/27", "rollout-real.jsonl", [tokenCount(5)], modified: Date(timeIntervalSince1970: 1_790_000_000))
        let link = codex.home.appendingPathComponent(".codex/sessions/2026/11/27/rollout-link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(codex.reader.newestRollout()?.lastPathComponent == "rollout-real.jsonl")
    }

    @Test func onlyTheNewestDayFoldersAreWalked() throws {
        let codex = try CodexHome()
        defer { codex.cleanup() }
        for day in 1...6 {
            try FileManager.default.createDirectory(
                at: codex.home.appendingPathComponent(".codex/sessions/2026/11/0\(day)"), withIntermediateDirectories: true)
        }
        let days = codex.reader.dayFolders().map(\.lastPathComponent)
        #expect(days == ["06", "05", "04", "03"])
    }

    @Test func theLastReadableLineWins() {
        let tail = [
            tokenCount(20),
            #"{"timestamp":"2026-11-28T11:25:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":null}}}"#,
            #"{"truncated": "token_count" "rate_limits""#,
            "",
        ].joined(separator: "\n")
        #expect(CodexLimitsReader.limits(rolloutTail: tail)?.primary?.usedPercent == 20)
        #expect(CodexLimitsReader.limits(rolloutTail: "nothing here") == nil)
    }

    @Test func secondaryAndRelativeResetsAreRead() throws {
        let line = tokenCount(
            30, at: "2026-11-28T11:00:00Z",
            extra: #","secondary":{"used_percent":55,"window_minutes":300,"resets_in_seconds":600}"#)
        let limits = try #require(CodexLimitsReader.limits(rolloutTail: line))
        let observed = try #require(CodexLimitsReader.date("2026-11-28T11:00:00Z"))
        #expect(limits.secondary?.resetsAt == observed.addingTimeInterval(600))
        #expect(limits.secondary?.observedAt == observed)
    }

    @Test(arguments: [
        #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":1}}}}"#,
        #"{"timestamp":"2026-11-28T11:00:00Z","payload":{"type":"other","rate_limits":{}}}"#,
        #"{"timestamp":"2026-11-28T11:00:00Z","payload":{"type":"token_count"}}"#,
        #"{"timestamp":"yesterday","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":1}}}}"#,
    ])
    func recordsWithoutTheEssentialsAreSkipped(_ json: String) throws {
        let record = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(CodexLimitsReader.limits(record: record) == nil)
    }

    @Test func hostileWindowValuesAreDroppedOrBounded() throws {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        func window(_ json: String) throws -> UsageWindow? {
            CodexLimitsReader.window(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)), observedAt: observed)
        }
        #expect(try window(#"{"used_percent":"lots"}"#) == nil)
        #expect(try window(#"{"used_percent":-1}"#) == nil)
        let wild = try #require(try window(#"{"used_percent":1e9,"resets_at":1e30,"window_minutes":-5}"#))
        #expect(wild.usedPercent == 100)
        #expect(wild.resetsAt == nil)
        #expect(wild.windowMinutes == nil)
        #expect(try window(#"{"used_percent":1,"resets_in_seconds":1e12}"#)?.resetsAt == nil)
        #expect(CodexLimitsReader.date(String(repeating: "9", count: 80)) == nil)
    }

    @Test func tailReadsOnlyTheEndOfALargeFile() throws {
        let codex = try CodexHome()
        defer { codex.cleanup() }
        let filler = String(repeating: "x", count: CodexLimitsReader.tailBytes)
        let file = try codex.write("2026/11/28", "rollout-big.jsonl", [tokenCount(1), filler, tokenCount(2)])
        let tail = try #require(CodexLimitsReader.tail(of: file))
        #expect(tail.utf8.count == CodexLimitsReader.tailBytes)
        #expect(CodexLimitsReader.limits(rolloutTail: tail)?.primary?.usedPercent == 2)
        #expect(CodexLimitsReader.tail(of: codex.home.appendingPathComponent("missing")) == nil)
    }
}
