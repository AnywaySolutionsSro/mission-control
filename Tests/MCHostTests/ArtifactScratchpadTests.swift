import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A2: the session's own Claude Code scratchpad as a second artifact root, and paths the
/// agent mentions listed as artifacts. Every refusal path is here: another session's
/// scratchpad, a symlink escape, a secret, a folder not owned by the user, anything else.
@Suite struct ArtifactScratchpadTests {
    static let sessionId = "10b9e52f-0a5e-45d6-b7c9-f5c75f2d93a2"
    static let otherId = "aaaaaaaa-0a5e-45d6-b7c9-f5c75f2d93a2"
    static let projectName = "-Users-me-code-site"

    /// A fake `/private/tmp/claude-<uid>` with this session's and another session's scratchpad,
    /// next to a project.
    struct Pad {
        let base: URL
        var tmp: String { base.appendingPathComponent("claude-501").path }
        var project: String { base.appendingPathComponent("project").path }
        var home: String { base.appendingPathComponent("home").path }
        var scratchpad: String { tmp + "/\(projectName)/\(sessionId)/scratchpad" }
        var otherScratchpad: String { tmp + "/\(projectName)/\(otherId)/scratchpad" }
        var transcript: String { home + "/.claude/projects/\(projectName)/\(sessionId).jsonl" }

        init() throws {
            base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-pad-\(UUID().uuidString.prefix(8))")
            for dir in [project + "/docs", scratchpad + "/unlighthouse/.unlighthouse/reports", otherScratchpad, home, base.path + "/outside"] {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            try write(scratchpad + "/unlighthouse/.unlighthouse/reports/lighthouse.html", "<html>report</html>")
            try write(scratchpad + "/.env", "TOKEN=1")
            try write(scratchpad + "/notes/id_ed25519.txt", "key")
            try write(otherScratchpad + "/theirs.html", "theirs")
            try write(base.path + "/outside/secret.txt", "outside")
            try FileManager.default.createSymbolicLink(atPath: scratchpad + "/escape.txt", withDestinationPath: base.path + "/outside/secret.txt")
            try write(project + "/docs/report.md", "# report")
        }

        func write(_ path: String, _ text: String) throws {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        }

        func service(owner: uid_t = getuid()) -> ArtifactService {
            var config = ArtifactService.Configuration(
                gitRunner: ArtifactRunner.standard(), git: .fake, packRunner: ArtifactRunner.standard(),
                tempRoot: base.appendingPathComponent("packs"), home: home, clock: { Date() })
            config.scratchpadBase = tmp
            config.scratchpadOwner = owner
            return ArtifactService(config)
        }

        func roots(_ mentions: [String], transcript: String? = nil) -> ArtifactRoots {
            ArtifactRoots(project: project, transcript: transcript ?? self.transcript) { mentions }
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: The scratchpad root

    @Test func onlyTheSessionsOwnUserOwnedScratchpadIsARoot() throws {
        let pad = try Pad()
        defer { pad.remove() }
        let uid = getuid()
        #expect(ClaudeScratchpad.root(transcript: pad.transcript, base: pad.tmp, uid: uid) == pad.scratchpad)
        #expect(ClaudeScratchpad.root(transcript: nil, base: pad.tmp, uid: uid) == nil)
        #expect(ClaudeScratchpad.root(transcript: pad.home + "/.claude/projects/x/not-a-uuid.jsonl", base: pad.tmp, uid: uid) == nil)
        // No such session folder, or a folder someone else owns.
        let missing = pad.home + "/.claude/projects/\(Self.projectName)/\(UUID().uuidString.lowercased()).jsonl"
        #expect(ClaudeScratchpad.root(transcript: missing, base: pad.tmp, uid: uid) == nil)
        #expect(ClaudeScratchpad.root(transcript: pad.transcript, base: pad.tmp, uid: uid + 1) == nil)
        #expect(ClaudeScratchpad.defaultBase(uid: 501) == "/private/tmp/claude-501")
    }

    @Test func aSymlinkedScratchpadIsNoRoot() throws {
        let pad = try Pad()
        defer { pad.remove() }
        let session = pad.tmp + "/\(Self.projectName)/\(Self.otherId)"
        try FileManager.default.removeItem(atPath: session + "/scratchpad")
        try FileManager.default.createSymbolicLink(atPath: session + "/scratchpad", withDestinationPath: pad.base.path + "/outside")
        let transcript = pad.home + "/.claude/projects/\(Self.projectName)/\(Self.otherId).jsonl"
        #expect(ClaudeScratchpad.root(transcript: transcript, base: pad.tmp, uid: getuid()) == nil)
    }

    // MARK: Mentions

    @Test func mentionsAreLocatedInTheProjectOrTheScratchpadOnly() throws {
        let pad = try Pad()
        defer { pad.remove() }
        func locate(_ mention: String, scratchpad: String? = pad.scratchpad) -> (ArtifactRoot, String)? {
            ArtifactMentions.locate(mention, project: pad.project, scratchpad: scratchpad, home: pad.home)
        }
        #expect(locate("docs/report.md")! == (.project, "docs/report.md"))
        #expect(locate(pad.project + "/docs/report.md")! == (.project, "docs/report.md"))
        #expect(locate(pad.scratchpad + "/a/b.html")! == (.scratchpad, "a/b.html"))
        // `/var/…` and `/private/var/…` name the same folder.
        let unprivate = pad.scratchpad.replacingOccurrences(of: "/private/", with: "/")
        #expect(locate(unprivate + "/a/b.html")! == (.scratchpad, "a/b.html"))
        // Another session's scratchpad, anything else in /tmp, the home folder: never.
        #expect(locate(pad.otherScratchpad + "/theirs.html") == nil)
        #expect(locate("/private/tmp/x/y.html") == nil)
        #expect(locate("~/notes/a.txt") == nil)
        #expect(locate(pad.scratchpad + "/a/b.html", scratchpad: nil) == nil)
        // A root that does not exist has no real path to add.
        #expect(ArtifactMentions.aliases("/nonexistent-mc/x") == ["/nonexistent-mc/x", "/nonexistent-mc/x"])
    }

    @Test func listsMentionedFilesFromBothRootsAndRefusesTheRest() async throws {
        let pad = try Pad()
        defer { pad.remove() }
        let report = pad.scratchpad + "/unlighthouse/.unlighthouse/reports/lighthouse.html"
        let mentions = [
            report, "docs/report.md", pad.project + "/docs/report.md",
            pad.otherScratchpad + "/theirs.html", pad.scratchpad + "/escape.txt", pad.scratchpad + "/.env",
            pad.scratchpad + "/notes/id_ed25519.txt", pad.base.path + "/outside/secret.txt", "docs/missing.md",
        ]
        let service = pad.service()
        let items = ArtifactServiceTests.items(await service.list(sessionId: "s", roots: pad.roots(mentions)))
        #expect(items.map(\.relativePath) == ["unlighthouse/.unlighthouse/reports/lighthouse.html", "docs/report.md"])
        #expect(items.allSatisfy { $0.origin == .mentioned })
        let lighthouse = try #require(items.first)
        #expect(lighthouse.isInScratchpad && lighthouse.projectPath == pad.scratchpad && lighthouse.kind == .html)
        #expect(items[1].root == nil && items[1].projectPath == pad.project)
        // The scratchpad report is read like any artifact.
        let read = await service.readChunk(
            client: UUID(), sessionId: "s", roots: pad.roots(mentions), artifactId: lighthouse.id, offset: 0, length: 100)
        #expect(read == [.artifactChunk(id: lighthouse.id, offset: 0, data: Data("<html>report</html>".utf8), eof: true)])
    }

    @Test func aScratchpadArtifactIsRecheckedOnEveryRead() async throws {
        let pad = try Pad()
        defer { pad.remove() }
        let mention = pad.scratchpad + "/unlighthouse/.unlighthouse/reports/lighthouse.html"
        let service = pad.service()
        let items = ArtifactServiceTests.items(await service.list(sessionId: "s", roots: pad.roots([mention])))
        let id = try #require(items.first?.id)
        // The session moved on to another conversation: its old scratchpad is no root now.
        let moved = pad.roots([mention], transcript: pad.home + "/.claude/projects/\(Self.projectName)/\(Self.otherId).jsonl")
        let refused = await service.readChunk(client: UUID(), sessionId: "s", roots: moved, artifactId: id, offset: 0, length: 10)
        #expect(ArtifactServiceTests.error(refused) == .notFound)
        // Not owned by this user: listed nowhere.
        let foreign = pad.service(owner: getuid() + 1)
        #expect(ArtifactServiceTests.items(await foreign.list(sessionId: "s", roots: pad.roots([mention]))).isEmpty)
    }

    @Test func aPinnedFileMentionedAgainIsListedOnce() async throws {
        let pad = try Pad()
        defer { pad.remove() }
        let service = pad.service()
        let roots = pad.roots(["docs/report.md"])
        let pinned = ArtifactServiceTests.items(await service.pin(sessionId: "s", roots: roots, relativePath: "docs/report.md"))
        #expect(pinned.map(\.origin) == [.pinned])
        let unpinned = ArtifactServiceTests.items(await service.unpin(sessionId: "s", roots: roots, relativePath: "docs/report.md"))
        #expect(unpinned.map(\.origin) == [.mentioned])
    }

    @Test func aBundleInTheScratchpadIsPacked() async throws {
        let pad = try Pad()
        defer { pad.remove() }
        try pad.write(pad.scratchpad + "/out/Demo.app/Contents/Info.plist", "plist")
        let service = pad.service()
        let roots = pad.roots([pad.scratchpad + "/out/Demo.app"])
        let items = ArtifactServiceTests.items(await service.list(sessionId: "s", roots: roots))
        let id = try #require(items.first?.id)
        let replies = await service.prepare(client: UUID(), sessionId: "s", roots: roots, artifactId: id)
        guard case .artifactPrepared(let prepared)? = replies.first else {
            Issue.record("expected a packed bundle, got \(replies)")
            return
        }
        #expect(prepared.artifactId == id)
    }
}

/// The engine hands the session's transcript and its agent's mentions to the service.
@Suite struct HostEngineMentionTests {
    /// Every transcript line is an assistant message.
    struct AssistantLines: TimelineParser {
        mutating func consume(line: Substring) -> [TimelineItem] {
            let parts = line.split(separator: " ", maxSplits: 1)
            let kind: TimelineItem.Kind = parts[0] == "u" ? .userMessage(text: String(parts[1])) : .assistantText(text: String(parts[1]))
            return [TimelineItem(id: UUID().uuidString, at: Date(timeIntervalSince1970: 0), kind: kind)]
        }
    }

    @Test func listingsIncludeWhatTheAgentMentioned() async throws {
        let dir = try TranscriptDir()
        let timeline = TimelineService(
            roots: [.claude: dir.root], locate: { _ in dir.transcript }, makeParser: { _ in AssistantLines() },
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, log: { _ in })
        let h = try EngineHarness(timeline: timeline, home: "/h")
        defer {
            h.cleanup()
            dir.cleanup()
        }
        let session = try h.addSession()
        try Data("r".utf8).write(to: URL(fileURLWithPath: h.projectPath).appendingPathComponent("report.html"))
        try dir.append("a Wrote demo/report.html and \(h.projectPath)/report.html\nu also see x/y.txt\n")
        let roots = await h.engine.artifactRoots(of: session)
        #expect(await roots.mentions() == ["demo/report.html", h.projectPath + "/report.html"])
        // The session is bound to no conversation and its id is no UUID: no scratchpad.
        #expect(roots.transcript == nil)
        try h.store.setConversation(ArtifactScratchpadTests.sessionId, sessionId: "s-1")
        #expect(await h.engine.artifactRoots(of: session).transcript?.hasSuffix(ArtifactScratchpadTests.sessionId + ".jsonl") == true)
        let codex = SessionInfo(
            id: "s-2", name: "mc-demo-2", projectPath: h.projectPath, status: .idle, lastActivity: Date(), task: nil, agent: .codex)
        #expect(await h.engine.artifactRoots(of: codex).transcript == nil)
        let clock = h.clock
        await h.engine.useArtifacts(ArtifactService(.init(
            gitRunner: ArtifactRunner.standard(), git: .fake, packRunner: ArtifactRunner.standard(),
            tempRoot: h.base.appendingPathComponent("artifacts"), home: h.base.path, clock: { clock.now })))
        let listed = ArtifactServiceTests.items(await h.engine.handle(.listArtifacts(sessionId: "s-1")))
        #expect(listed.map(\.relativePath) == ["report.html"])
        #expect(listed.first?.origin == .mentioned)
    }

    @Test func aClaudeSessionWithAUUIDFindsItsDefaultTranscript() async throws {
        let h = try EngineHarness(home: "/h")
        defer { h.cleanup() }
        let session = try h.addSession(id: ArtifactScratchpadTests.sessionId)
        let roots = await h.engine.artifactRoots(of: session)
        #expect(roots.transcript?.hasPrefix("/h/.claude/projects/") == true)
        #expect(roots.transcript?.hasSuffix("/" + ArtifactScratchpadTests.sessionId + ".jsonl") == true)
        #expect(await roots.mentions().isEmpty)
        // An engine that was given no home reads no transcript at all.
        try await withHarness { bare in
            let same = try bare.addSession(id: ArtifactScratchpadTests.sessionId)
            #expect(await bare.engine.artifactRoots(of: same).transcript == nil)
        }
    }
}
