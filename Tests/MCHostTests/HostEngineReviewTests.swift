import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// The engine serving the review: change lists, file diffs, file chunks, start commits.
@Suite(.realProcesses) struct HostEngineReviewTests {
    /// The harness's `demo` project as a real repository with one commit.
    static func repository(_ h: EngineHarness) throws -> GitRepo {
        try FileManager.default.removeItem(atPath: h.projectPath + "/.git")
        let repo = try GitRepo(at: URL(fileURLWithPath: h.projectPath))
        try repo.write("a.txt", "one\ntwo\n")
        try repo.commitAll()
        return repo
    }

    @Test func listsDiffsAndReadsASessionsChanges() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try Self.repository(h)
            try h.addSession()
            try repo.write("a.txt", "one\nTWO\n")
            try repo.write("b.md", "# Title\n")
            let replies = await h.engine.handle(.listChanges(sessionId: "s-1", base: .head))
            guard case .changes(let list) = replies.first else { Issue.record("no changes: \(replies)"); return }
            #expect(list.sessionId == "s-1")
            #expect(list.baseCommit == String(repo.head.prefix(12)))
            #expect(list.files.map(\.path) == ["a.txt", "b.md"])
            #expect(list.error == nil)

            let diff = await h.engine.handle(.fileDiff(sessionId: "s-1", path: "a.txt", base: .head))
            guard case .fileDiff(let fileDiff) = diff.first else { Issue.record("no diff"); return }
            #expect(fileDiff.hunks.first?.lines.map(\.kind) == [.context, .removed, .added])

            let chunk = await h.engine.handle(.readFile(sessionId: "s-1", path: "b.md", startLine: 1))
            #expect(chunk == [.fileChunk(FileChunk(sessionId: "s-1", path: "b.md", startLine: 1, lines: ["# Title"], totalLines: 1, byteSize: 8))])
        }
    }

    @Test func theReviewPanelShowsAFilesOwnPatchAndSaysWhatItLeftOut() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try Self.repository(h)
            try repo.write("conf", "one\ntwo\n")
            try repo.commitAll()
            try h.addSession()
            try FileManager.default.removeItem(at: repo.url.appendingPathComponent("conf"))
            try repo.write("conf/.env", "TOKEN=placeholder-secret\n")
            try repo.git("add", "-A")
            let replies = await h.engine.handle(.fileDiff(sessionId: "s-1", path: "conf", base: .head))
            let hunk = DiffHunk(
                oldStart: 1, oldCount: 2, newStart: 0, newCount: 0, section: "",
                lines: [DiffHunkLine(kind: .removed, text: "one"), DiffHunkLine(kind: .removed, text: "two")])
            #expect(replies == [.fileDiff(FileDiff(
                sessionId: "s-1", path: "conf", base: .head, hunks: [hunk],
                note: "Changes to other files under this path are not shown."))])
            // The note travels; a diff without one encodes as before.
            let wire = String(decoding: try JSONEncoder().encode(replies), as: UTF8.self)
            #expect(wire.contains("\"note\":\"Changes to other files under this path are not shown.\"") && !wire.contains("placeholder"))
            let plain = try JSONEncoder().encode(FileDiff(sessionId: "s", path: "a", base: .head, hunks: []))
            #expect(!String(decoding: plain, as: UTF8.self).contains("note"))
            #expect(try JSONDecoder().decode(FileDiff.self, from: plain).note == nil)
        }
    }

    @Test func errorsComeBackInTheAnswer() async throws {
        try await withHarness(realGit: true) { h in
            try h.addSession()
            let replies = await h.engine.handle(.listChanges(sessionId: "s-1", base: .sessionStart))
            #expect(replies == [.changes(ChangeList(
                sessionId: "s-1", base: .sessionStart, baseCommit: nil, files: [], totalFiles: 0, error: "not a git repository"))])
            let diff = await h.engine.handle(.fileDiff(sessionId: "s-1", path: "a.txt", base: .head))
            #expect(diff == [.fileDiff(FileDiff(sessionId: "s-1", path: "a.txt", base: .head, hunks: [], refusal: "not a git repository"))])
        }
    }

    @Test func emptyRepositoriesSayEmpty() async throws {
        try await withHarness(realGit: true) { h in
            try FileManager.default.removeItem(atPath: h.projectPath + "/.git")
            let repo = try GitRepo(at: URL(fileURLWithPath: h.projectPath))
            try repo.write("a.txt", "x\n")
            try h.addSession()
            let replies = await h.engine.handle(.listChanges(sessionId: "s-1", base: .head))
            guard case .changes(let list) = replies.first else { Issue.record("no changes"); return }
            #expect(list.baseCommit == "empty")
        }
    }

    @Test func oversizedDiffAnswersAreCut() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try Self.repository(h)
            try h.addSession()
            // Control characters become 8-character tokens: the answer outgrows its budget.
            let hostile = String(repeating: String(repeating: "\u{01}", count: 1_000) + "\n", count: 480)
            try repo.write("a.txt", hostile)
            let replies = await h.engine.handle(.fileDiff(sessionId: "s-1", path: "a.txt", base: .head))
            #expect(replies == [.fileDiff(FileDiff(sessionId: "s-1", path: "a.txt", base: .head, hunks: [], tooLarge: true))])
        }
    }

    @Test func unknownSessionsAndStoreFailures() async throws {
        try await withHarness(realGit: true) { h in
            #expect(await h.engine.handle(.listChanges(sessionId: "nope", base: .head)) == [.error("unknown session")])
            #expect(await h.engine.handle(.readFile(sessionId: "nope", path: "a", startLine: 1)) == [.error("unknown session")])
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handle(.fileDiff(sessionId: "s-1", path: "a", base: .head)) == [.error("store failure")])
            #expect(await h.engine.handleReview(.listProjects) == [])
        }
    }

    @Test func startingASessionRecordsItsStartCommitAndRetiringForgetsIt() async throws {
        try await withHarness(realGit: true) { h in
            let repo = try Self.repository(h)
            let recorder = await h.subscribe()
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil))
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession != nil } })
            let id = try #require(recorder.events.compactMap(\.updatedSession).first?.id)
            let starts = await h.engine.reviewStarts
            #expect(starts.commit(for: id) == repo.head)

            try repo.write("a.txt", "changed\n")
            try repo.commitAll("agent")
            let replies = await h.engine.handle(.listChanges(sessionId: id, base: .sessionStart))
            guard case .changes(let list) = replies.first else { Issue.record("no changes"); return }
            #expect(list.files.map(\.path) == ["a.txt"])

            _ = await h.engine.handle(.retire(sessionId: id))
            #expect(starts.commit(for: id) == nil)
            recorder.cancel()
        }
    }

    @Test func aStartCommitThatCannotBeStoredIsLogged() async throws {
        let logged = Mutex<[String]>([])
        let h = try EngineHarness(log: { line in logged.withLock { $0.append(line) } }, git: { EngineHarness.realGit($0) }, review: ChangeReview(tools: GitFixture.tools()))
        defer { h.cleanup() }
        _ = try Self.repository(h)
        try Data("in the way".utf8).write(to: h.paths.root.appendingPathComponent("review"))
        let session = try h.addSession()
        await h.engine.recordReviewStart(of: session)
        #expect(logged.withLock { $0 }.contains { $0.contains("could not record the start commit") })
    }

    @Test func fittingHalvesUntilTheAnswerFits() {
        let big = String(repeating: "x", count: 200_000)
        let message = HostEngine.fitted(Array(repeating: big, count: 10)) { items in
            .error(items.joined())
        }
        guard case .error(let text) = message else { Issue.record("wrong message"); return }
        #expect(text.utf8.count == 2 * big.utf8.count)
        #expect(HostEngine.fits(.error("small")))
        #expect(!HostEngine.fits(.error(String(repeating: "x", count: ReviewLimits.maxAnswerBytes))))
        #expect(HostEngine.fitted([String]()) { .error($0.joined()) } == .error(""))
    }
}
