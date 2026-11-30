import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A home and a project folder of the test's own, under the temporary directory: no test
/// reads the real home or a real project. Removed when the value goes.
final class ScratchHome: @unchecked Sendable {
    static let conversation = "00000000-0000-4000-8000-000000000001"

    let root: URL
    var home: String { root.appendingPathComponent("home").path }
    var project: String { root.appendingPathComponent("project").path }
    var projects: URL { ClaudeTranscriptPath.allowedRoot(home: home) }

    init() throws {
        let made = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("octopod-c4-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: made.appendingPathComponent("home"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: made.appendingPathComponent("project"), withIntermediateDirectories: true)
        // The real path: the temporary directory is behind a symlink.
        root = URL(fileURLWithPath: try #require(TranscriptTailer.realPath(made.path)))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// Where the CLI would write `conversation`'s transcript, under `projects`.
    func transcript(_ conversation: String = ScratchHome.conversation, projects: URL? = nil) throws -> URL {
        let resolved = try #require(ClaudeTranscriptPath.resolve(cwd: project, sessionId: conversation, home: home))
        let folder = (projects ?? self.projects).appendingPathComponent(resolved.deletingLastPathComponent().lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(resolved.lastPathComponent)
    }

    /// Writes the lines of a `claude-transcript-<name>` fixture as `conversation`'s transcript.
    @discardableResult
    func write(_ name: String, as conversation: String = ScratchHome.conversation, projects: URL? = nil) throws -> URL {
        let url = try transcript(conversation, projects: projects)
        try Data(try TranscriptFixtures.lines(name).joined(separator: "\n").utf8).write(to: url, options: .atomic)
        return url
    }
}

/// C4: a Claude conversation's history is its transcript, read once, bounded, and only from
/// the projects folder.
struct ClaudeHistoryTests {
    private let id = ScratchHome.conversation

    private func expected(_ name: String) throws -> [TimelineItem] {
        try TranscriptFixtures.history(name)
    }

    @Test func historyReadsTheTranscriptOnce() throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        let items = ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home)
        #expect(items == (try expected("tools")))
        // Each id once: a tool call is what it last was, where it first stood.
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(!items.isEmpty)
    }

    @Test func historyRefusesPathsOutsideTheProjectsFolder() throws {
        let scratch = try ScratchHome()
        try scratch.write("tools")
        #expect(ClaudeHistory.read(conversationId: "../../x", cwd: scratch.project, home: scratch.home).isEmpty)
        #expect(ClaudeHistory.read(conversationId: "", cwd: scratch.project, home: scratch.home).isEmpty)
        #expect(ClaudeHistory.read(conversationId: "-rf", cwd: scratch.project, home: scratch.home).isEmpty)
        // A folder name that would be empty names no project.
        #expect(ClaudeHistory.read(conversationId: id, cwd: "", home: scratch.home).isEmpty)
        // Another conversation, another project, another home: nothing of this one's.
        #expect(ClaudeHistory.read(conversationId: "00000000-0000-4000-8000-000000000002", cwd: scratch.project, home: scratch.home).isEmpty)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.home, home: scratch.home).isEmpty)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.project).isEmpty)
        // A projects folder whose transcripts could not have a path at all.
        let endless = URL(fileURLWithPath: "/" + String(repeating: "d", count: 2_000))
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, projects: endless).isEmpty)
    }

    @Test func aTranscriptBehindASymlinkIsNotRead() throws {
        let scratch = try ScratchHome()
        let outside = scratch.root.appendingPathComponent("outside.jsonl")
        try Data(try TranscriptFixtures.lines("tools").joined(separator: "\n").utf8).write(to: outside)
        // The file itself is a link.
        let linked = try scratch.transcript()
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home).isEmpty)
        // The project's folder is a link to one outside the projects folder.
        let folder = linked.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        let elsewhere = scratch.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: outside, to: elsewhere.appendingPathComponent(linked.lastPathComponent))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home).isEmpty)
    }

    @Test func aLongTranscriptIsReadFromItsEnd() throws {
        let scratch = try ScratchHome()
        try scratch.write("normal")
        let lines = try TranscriptFixtures.lines("normal")
        let whole = try expected("normal")
        #expect(whole.count > 2)
        // Room for the last two lines and a piece of the one before: that piece is no line.
        let tail = lines.suffix(2).map(\.utf8.count).reduce(0, +) + 1 + 10
        var parser = ClaudeTranscriptParser()
        let newest = TranscriptFixtures.timeline(lines.suffix(2).flatMap { parser.consume(line: $0) })
        let read = ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home, limitBytes: tail)
        #expect(read == newest)
        #expect(read.count < whole.count)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home, limitBytes: 0).isEmpty)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home, limitBytes: -5).isEmpty)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home, limitBytes: .max) == whole)
    }

    @Test func onlyTheNewestItemsAreReturned() throws {
        let scratch = try ScratchHome()
        let count = ClaudeHistory.maxItems + 25
        let lines = (0..<count).map { index in
            #"{"type":"user","uuid":"u-\#(index)","timestamp":"2026-11-28T10:00:00.000Z","isSidechain":false,"message":{"role":"user","content":"message \#(index)"}}"#
        }
        try Data(lines.joined(separator: "\n").appending("\n").utf8).write(to: try scratch.transcript())
        let items = ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home)
        #expect(items.count == ClaudeHistory.maxItems)
        #expect(items.first?.id == "u-25")
        #expect(items.last?.id == "u-\(count - 1)")
    }

    @Test func aTranscriptReplacedWhileItIsReadIsReadFromItsStart() throws {
        let scratch = try ScratchHome()
        let url = try scratch.write("tools")
        let items = ClaudeHistory.read(conversationId: id, cwd: scratch.project, projects: scratch.projects) {
            // Another file takes its place between the two looks at it.
            try? FileManager.default.removeItem(at: url)
            _ = try? scratch.write("normal")
        }
        #expect(items == (try expected("normal")))
    }

    @Test func theProjectsFolderFollowsTheSessionsEnvironment() throws {
        #expect(ClaudeHistory.projects(environment: ["HOME": "/tmp/octopod-home"])?.path == "/tmp/octopod-home/.claude/projects")
        #expect(ClaudeHistory.projects(environment: ["HOME": "/tmp/octopod-home", "CLAUDE_CONFIG_DIR": "/tmp/octopod-config"])?.path
            == "/tmp/octopod-config/projects")
        // A value that is no absolute path names no folder.
        #expect(ClaudeHistory.projects(environment: ["HOME": "/tmp/octopod-home", "CLAUDE_CONFIG_DIR": "relative"])?.path
            == "/tmp/octopod-home/.claude/projects")
        #expect(ClaudeHistory.projects(environment: ["HOME": "relative"]) == nil)
        #expect(ClaudeHistory.projects(environment: [:]) == nil)
        // A moved configuration folder is read like the default one.
        let scratch = try ScratchHome()
        let moved = scratch.root.appendingPathComponent("config/projects")
        try scratch.write("tools", projects: moved)
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, projects: moved) == (try expected("tools")))
        #expect(ClaudeHistory.read(conversationId: id, cwd: scratch.project, home: scratch.home).isEmpty)
    }

    @Test func aForksHistoryEndsAtItsPoint() throws {
        let items = try expected("tools")
        let middle = try #require(items.dropFirst().first)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ClaudeHistory.cut(items, after: middle.id, at: now) == Array(items.prefix(2)))
        #expect(ClaudeHistory.cut(items, after: nil, at: now) == items)
        // A point that is not among the items read: nothing of the source may be shown.
        #expect(ClaudeHistory.cut(items, after: "no-such-item", at: now) == [
            TimelineItem(id: ClaudeHistory.forkNoticeId, at: now, kind: .notice(text: ClaudeHistory.forkNoticeText)),
        ])
    }
}

/// The stream's text ids are counted for a bounded number of messages.
@Suite struct ClaudeStreamTextIdsTests {
    @Test func pastTheCountedMessagesTextKeepsTheTranscriptsId() {
        var names = ClaudeHistory.StreamTextIds()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let text = { (id: String) in TimelineItem(id: id, at: at, kind: .assistantText(text: "hi")) }
        for index in 0..<ClaudeHistory.StreamTextIds.maxMessages {
            #expect(names.named(text("t\(index)"), message: "msg_\(index)").id == "msg_\(index):t0")
        }
        // A message already counted goes on counting; a new one is not counted.
        #expect(names.named(text("again"), message: "msg_0").id == "msg_0:t1")
        #expect(names.named(text("own-id"), message: "msg_new").id == "own-id")
        // Anything but assistant text, or text without a message, keeps its id.
        #expect(names.named(TimelineItem(id: "u", at: at, kind: .userMessage(text: "q")), message: "msg_1").id == "u")
        #expect(names.named(text("plain"), message: nil).id == "plain")
    }
}
