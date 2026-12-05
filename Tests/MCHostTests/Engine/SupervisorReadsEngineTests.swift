import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the engine answers the supervisor's review tools: a session's changes and diffs
/// through the review, and an artifact's text through `ArtifactService`. Temporary projects
/// only.
@Suite(.realProcesses) struct SupervisorReadsEngineTests {
    static let limit = 16 << 10

    /// The harness's project holding `files`, each listed by the artifact service's git.
    static func artifacts(_ h: EngineHarness, _ files: [String: Data], burst: Double = 32) async throws {
        let root = URL(fileURLWithPath: h.projectPath)
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let clock = h.clock
        var config = ArtifactService.Configuration(
            gitRunner: ArtifactRunner.standard(paths: files.keys.sorted()), git: .fake, packRunner: ArtifactRunner.standard(),
            tempRoot: h.base.appendingPathComponent("artifacts"), home: h.base.path, clock: { clock.now })
        config.burst = burst
        config.readsPerSecond = 1
        await h.engine.useArtifacts(ArtifactService(config))
    }

    // MARK: Changes and diffs

    @Test func aSessionsChangesAndDiffComeFromTheReview() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try HostEngineReviewTests.repository(h)
            try h.addSession()
            try repo.write("a.txt", "one\nTWO\n")
            try repo.write("b.md", "# Title\n")
            let list = try #require(await h.engine.supervisorChanges(sessionId: "s-1", base: .head))
            #expect(list.error == nil && list.base == .head && list.totalFiles == 2)
            #expect(list.baseCommit == String(repo.head.prefix(12)))
            #expect(list.files.map(\.path) == ["a.txt", "b.md"])
            #expect(list.files.map(\.status) == [.modified, .untracked])
            let diff = try #require(await h.engine.supervisorFileDiff(sessionId: "s-1", path: "a.txt", base: .head))
            #expect(diff.refusal == nil && diff.hunks.first?.lines.map(\.kind) == [.context, .removed, .added])
            // The review's own answers come back as they are: no start commit, an unlisted file.
            #expect(await h.engine.supervisorChanges(sessionId: "s-1", base: .sessionStart)?.error == "the session's start commit is unknown")
            #expect(await h.engine.supervisorFileDiff(sessionId: "s-1", path: "nope.txt", base: .head)?.refusal == "unknown file")
            #expect(await h.engine.supervisorFileDiff(sessionId: "s-1", path: "../a.txt", base: .head)?.refusal != nil)
        }
    }

    @Test func aSessionTheHostDoesNotRunHasNoChanges() async throws {
        try await withHarness(realGit: true) { h in
            _ = try HostEngineReviewTests.repository(h)
            #expect(await h.engine.supervisorChanges(sessionId: "nope", base: .head) == nil)
            #expect(await h.engine.supervisorFileDiff(sessionId: "nope", path: "a.txt", base: .head) == nil)
            #expect(await h.engine.supervisorArtifactText(sessionId: "nope", relativePath: "a.txt", maxBytes: Self.limit) == nil)
        }
    }

    @Test func aSensitiveFilesDiffIsRefusedByTheReview() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try HostEngineReviewTests.repository(h)
            try h.addSession()
            try repo.write(".env", "TOKEN=placeholder\n")
            let diff = try #require(await h.engine.supervisorFileDiff(sessionId: "s-1", path: ".env", base: .head))
            #expect(diff.refusal == "sensitive file" && diff.hunks.isEmpty)
            #expect(ReviewReadTools.describe(diff) == .failure(ToolRefusal("refused: sensitive file")))
        }
    }

    @Test func theSupervisorSeesAFilesOwnPatchAndTheNoteNeverTheOthers() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try HostEngineReviewTests.repository(h)
            let session = try h.addSession()
            try repo.write("conf", "one\n")
            try repo.commitAll()
            try FileManager.default.removeItem(at: repo.url.appendingPathComponent("conf"))
            try repo.write("conf/.env", "TOKEN=placeholder-secret\n")
            try repo.git("add", "-A")
            let engine = h.engine
            let context = ToolContext(kind: .chat, sessions: [session], app: .reading({ engine }, studio: .none))
            var allowance = RunAllowance(kind: .chat)
            let input = JSONValue.object(["sessionId": .string("s-1"), "path": .string("conf"), "base": .string("head")])
            #expect(await SupervisorTools.registry.call("session_diff", input: input, context: context, allowance: &allowance)
                == .text("(Changes to other files under this path are not shown.)\n@@ -1,1 +0,0 @@\n-one"))
        }
    }

    // MARK: Artifacts

    @Test func anArtifactIsReadOnlyWhenListedTextualAndNotSecret() async throws {
        try await withHarness(realGit: true) { h in
            try h.addSession()
            let id = "s-1"
            try await Self.artifacts(h, [
                "report.md": Data("# Report\n".utf8), "id_rsa": Data("key\n".utf8), "logo.png": Data("png".utf8),
                "notes/plan.txt": Data("plan\n".utf8), "page.html": Data("<p>hi</p>\n".utf8),
                "id_rsa.d/notes.md": Data("hidden\n".utf8), "data.bin": Data("bin".utf8),
            ])
            try Data("outside\n".utf8).write(to: URL(fileURLWithPath: h.projectPath).deletingLastPathComponent().appendingPathComponent("outside.md"))
            let engine = h.engine
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "report.md", maxBytes: 16 << 10) == "# Report\n")
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "notes/plan.txt", maxBytes: 16 << 10) == "plan\n")
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "page.html", maxBytes: 16 << 10) == "<p>hi</p>\n")
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "id_rsa", maxBytes: 16 << 10) == nil)
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "../outside.md", maxBytes: 16 << 10) == nil)
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "logo.png", maxBytes: 16 << 10) == nil)
            #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: "data.bin", maxBytes: 16 << 10) == nil)
            // Not listed: absent, a folder, the same file under another spelling, an absolute path.
            for path in ["missing.md", "notes", "./report.md", "notes/../report.md", h.projectPath + "/report.md", "", "-report.md"] {
                #expect(await engine.supervisorArtifactText(sessionId: id, relativePath: path, maxBytes: 16 << 10) == nil)
            }
        }
    }

    @Test func aSensitiveComponentIsRefusedBeforeTheServiceIsAsked() async throws {
        try await withHarness(realGit: true) { h in
            try h.addSession()
            let runner = ArtifactRunner.standard(paths: ["id_rsa", "secrets.pem", "ok.md"])
            let clock = h.clock
            await h.engine.useArtifacts(ArtifactService(.init(
                gitRunner: runner, git: .fake, packRunner: runner, tempRoot: h.base.appendingPathComponent("artifacts"), home: h.base.path,
                clock: { clock.now })))
            for path in ["id_rsa", ".env", "keys/id_rsa/notes.md", "a/.ENV", String(repeating: "a", count: 1_025) + ".md"] {
                #expect(await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: path, maxBytes: Self.limit) == nil)
            }
            for limit in [0, -1, Int.min] {
                #expect(await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: "ok.md", maxBytes: limit) == nil)
            }
            // None of these listed anything.
            #expect(runner.calls.isEmpty)
        }
    }

    @Test func anArtifactMustFitInOneReadAndBeText() async throws {
        try await withHarness(realGit: true) { h in
            try h.addSession()
            try await Self.artifacts(h, [
                "exact.txt": Data(repeating: UInt8(ascii: "a"), count: 64), "over.txt": Data(repeating: UInt8(ascii: "b"), count: 65),
                "empty.md": Data(), "latin.txt": Data([0x63, 0x61, 0x66, 0xE9]), "wide.md": Data("é€😀\n".utf8),
                "huge.txt": Data(repeating: UInt8(ascii: "c"), count: ArtifactLimits.maxChunkBytes + 1),
            ])
            let read = { (path: String, limit: Int) in
                await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: path, maxBytes: limit)
            }
            #expect(await read("exact.txt", 64) == String(repeating: "a", count: 64))
            #expect(await read("over.txt", 64) == nil)
            #expect(await read("over.txt", 65)?.utf8.count == 65)
            #expect(await read("empty.md", 1) == "")
            // Bytes that are not UTF-8 are not text.
            #expect(await read("latin.txt", 64) == nil)
            #expect(await read("wide.md", 64) == "é€😀\n")
            // A limit above one chunk still reads one chunk, never more.
            #expect(await read("huge.txt", Int.max) == nil)
            #expect(await read("exact.txt", Int.max) == String(repeating: "a", count: 64))
        }
    }

    @Test func aLinkOutOfTheProjectIsNeverRead() async throws {
        try await withHarness(realGit: true) { h in
            try h.addSession()
            try await Self.artifacts(h, ["real.md": Data("real\n".utf8)])
            let outside = h.base.appendingPathComponent("outside.md")
            try Data("OUTSIDE\n".utf8).write(to: outside)
            let link = URL(fileURLWithPath: h.projectPath).appendingPathComponent("link.md")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            let clock = h.clock
            await h.engine.useArtifacts(ArtifactService(.init(
                gitRunner: ArtifactRunner.standard(paths: ["real.md", "link.md"]), git: .fake, packRunner: ArtifactRunner.standard(),
                tempRoot: h.base.appendingPathComponent("artifacts"), home: h.base.path, clock: { clock.now })))
            #expect(await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: "real.md", maxBytes: Self.limit) == "real\n")
            #expect(await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: "link.md", maxBytes: Self.limit) == nil)
        }
    }

    @Test func aReadTheServiceRefusesIsNoText() async throws {
        try await withHarness(realGit: true) { h in
            try h.addSession()
            // One read allowed, then the service's rate limit refuses.
            try await Self.artifacts(h, ["report.md": Data("# Report\n".utf8)], burst: 1)
            #expect(await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: "report.md", maxBytes: Self.limit) == "# Report\n")
            #expect(await h.engine.supervisorArtifactText(sessionId: "s-1", relativePath: "report.md", maxBytes: Self.limit) == nil)
        }
    }

    // MARK: Wiring

    @Test func theToolsReadThroughTheEngine() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try HostEngineReviewTests.repository(h)
            let session = try h.addSession()
            try repo.write("a.txt", "one\nTWO\n")
            try await Self.artifacts(h, ["report.md": Data("# Report\n".utf8)])
            let engine = h.engine
            let context = ToolContext(kind: .chat, sessions: [session], app: .reading({ engine }, studio: .none))
            var allowance = RunAllowance(kind: .chat)
            let call = { (name: String, input: [String: String]) in
                await SupervisorTools.registry.call(
                    name, input: .object(input.mapValues(JSONValue.string)), context: context, allowance: &allowance)
            }
            #expect(await call("session_changes", ["sessionId": "s-1", "base": "head"]) == .text(
                "2 files changed since the last commit (base \(repo.head.prefix(12)))\nM a.txt +1 −1\n? report.md"))
            #expect(await call("session_diff", ["sessionId": "s-1", "path": "a.txt", "base": "head"])
                == .text("@@ -1,2 +1,2 @@\n one\n-two\n+TWO"))
            #expect(await call("session_changes", ["sessionId": "s-1"])
                == .refused("the changes cannot be read: the session's start commit is unknown"))
            #expect(await call("read_artifact", ["sessionId": "s-1", "path": "report.md"]) == .text("# Report\n"))
            #expect(await call("read_artifact", ["sessionId": "s-1", "path": "a.txt"]) == .refused(ReviewReadTools.notAnArtifact.reason))
        }
    }

    @Test func withoutAnEngineNothingIsRead() async {
        let gone = SupervisorAppAccess.reading({ nil }, studio: .none)
        #expect(await gone.changes("s-1", .head) == nil)
        #expect(await gone.fileDiff("s-1", "a.txt", .head) == nil)
        #expect(await gone.artifactText("s-1", "report.md", Self.limit) == nil)
        // The defaults read nothing either.
        let none = SupervisorAppAccess()
        #expect(await none.changes("s-1", .head) == nil)
        #expect(await none.fileDiff("s-1", "a.txt", .head) == nil)
        #expect(await none.artifactText("s-1", "report.md", Self.limit) == nil)
        #expect(await none.diskUsage("/nowhere", 1) == nil)
    }
}
