import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `ChangeReview` against real temporary repositories (and a fake git for failures).
@Suite struct ChangeReviewTests {
    let review = ChangeReview()
    let reader = ReviewFileReader(home: "/nonexistent-home")

    func withRepo(_ body: (GitRepo) async throws -> Void) async throws {
        let repo = try GitRepo()
        defer { repo.remove() }
        try await body(repo)
    }

    @Test func globalOptionsDisableEverythingThatRunsCode() {
        let options = ChangeReview.globalOptions(root: URL(fileURLWithPath: "/p"))
        #expect(options.starts(with: ["--no-pager", "--literal-pathspecs", "--no-optional-locks"]))
        #expect(options.contains("core.fsmonitor=false"))
        #expect(options.suffix(2) == ["-C", "/p"])
        #expect(options.contains("diff.submodule=short"))
        #expect(ChangeReview.diffOptions == [
            "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "--relative", "--submodule=short",
            "--src-prefix=a/", "--dst-prefix=b/",
        ])
    }

    @Test func workingTreeAndIndexAgainstHead() async throws {
        try await withRepo { repo in
            try repo.write("x.txt", "a\nb\nc\n")
            try repo.write("old.txt", "one\ntwo\nthree\nfour\n")
            try repo.write("b.bin", Data([0, 1, 2, 3]))
            try repo.write("gone.txt", "bye\n")
            try repo.commitAll()
            try repo.write("x.txt", "a\nB\nc\n")
            try repo.git("mv", "old.txt", "new.txt")
            try repo.write("b.bin", Data([0, 9, 9, 9]))
            try FileManager.default.removeItem(at: repo.url.appendingPathComponent("gone.txt"))
            try repo.write("staged.txt", "s\n")
            try repo.git("add", "staged.txt")
            try repo.write("new\nline.txt", "hostile\n")
            try repo.write(".gitignore", "ignored.txt\n")
            try repo.write("ignored.txt", "no\n")

            let listing = try await review.changes(root: repo.url, base: .head, startCommit: nil)
            #expect(listing.baseCommit == repo.head)
            let byPath = Dictionary(uniqueKeysWithValues: listing.files.map { ($0.path, $0) })
            #expect(byPath["x.txt"] == ChangedFile(path: "x.txt", status: .modified, added: 1, removed: 1))
            #expect(byPath["new.txt"]?.status == .renamed)
            #expect(byPath["new.txt"]?.oldPath == "old.txt")
            #expect(byPath["b.bin"]?.binary == true)
            #expect(byPath["gone.txt"]?.status == .deleted)
            #expect(byPath["staged.txt"]?.status == .added)
            #expect(byPath["new\nline.txt"]?.status == .untracked)
            #expect(byPath[".gitignore"]?.status == .untracked)
            #expect(byPath["ignored.txt"] == nil)
            #expect(listing.totalFiles == listing.files.count)

            let diff = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: "x.txt", base: .head, startCommit: nil, reader: reader)
            #expect(diff.hunks.count == 1)
            #expect(diff.hunks[0].lines.map(\.kind) == [.context, .removed, .added, .context])

            let renamed = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: "new.txt", base: .head, startCommit: nil, reader: reader)
            #expect(renamed.hunks.isEmpty && renamed.refusal == nil)

            let binary = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: "b.bin", base: .head, startCommit: nil, reader: reader)
            #expect(binary.binary)

            let untracked = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: "new\nline.txt", base: .head, startCommit: nil, reader: reader)
            #expect(untracked.hunks.first?.lines == [DiffHunkLine(kind: .added, text: "hostile")])
            #expect(untracked.hunks.first?.newStart == 1)

            let unknown = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: "ignored.txt", base: .head, startCommit: nil, reader: reader)
            #expect(unknown.refusal == "unknown file")
            let invalid = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: "../x", base: .head, startCommit: nil, reader: reader)
            #expect(invalid.refusal == ReviewFileReader.invalidPath)
        }
    }

    @Test func untrackedEdgeCases() async throws {
        try await withRepo { repo in
            try repo.write("empty.txt", "")
            try repo.write("bin.dat", Data([0, 0, 1]))
            try repo.write("big.txt", String(repeating: "x\n", count: ReviewLimits.maxDiffBytes))
            try repo.write("unreadable.txt", "x\n")
            let unreadable = repo.url.appendingPathComponent("unreadable.txt").path
            chmod(unreadable, 0)
            defer { chmod(unreadable, 0o644) }
            func diff(_ path: String) async throws -> FileDiff {
                try await review.fileDiff(sessionId: "s", root: repo.url, path: path, base: .head, startCommit: nil, reader: reader)
            }
            #expect(try await diff("empty.txt").hunks.isEmpty)
            #expect(try await diff("bin.dat").binary)
            #expect(try await diff("big.txt").tooLarge)
            #expect(try await diff("unreadable.txt").refusal == ReviewFileReader.notFound)
        }
    }

    @Test func emptyRepositoryComparesWithTheEmptyTree() async throws {
        try await withRepo { repo in
            try repo.write("a.txt", "a\n")
            try repo.git("add", "a.txt")
            let listing = try await review.changes(root: repo.url, base: .head, startCommit: nil)
            #expect(listing.baseCommit == ChangeReview.emptyTree)
            #expect(listing.files == [ChangedFile(path: "a.txt", status: .added, added: 1, removed: 0)])
            #expect(await review.head(root: repo.url) == nil)
        }
    }

    @Test func sensitiveFilesAreListedButNotShown() async throws {
        try await withRepo { repo in
            try repo.write(".env", "SECRET=1\n")
            try repo.commitAll()
            try repo.write(".env", "SECRET=2\n")
            let diff = try await review.fileDiff(
                sessionId: "s", root: repo.url, path: ".env", base: .head, startCommit: nil, reader: reader)
            #expect(diff.refusal == ReviewFileReader.sensitive)
            #expect(diff.hunks.isEmpty)
        }
    }

    @Test func sessionStartBase() async throws {
        try await withRepo { repo in
            try repo.write("a.txt", "1\n")
            try repo.commitAll()
            let start = repo.head
            try repo.write("a.txt", "2\n")
            try repo.commitAll("agent commit")
            try repo.write("b.txt", "new\n")
            try repo.git("add", "b.txt")
            let sinceStart = try await review.changes(root: repo.url, base: .sessionStart, startCommit: start)
            #expect(sinceStart.baseCommit == start)
            #expect(Set(sinceStart.files.map(\.path)) == ["a.txt", "b.txt"])
            let sinceHead = try await review.changes(root: repo.url, base: .head, startCommit: start)
            #expect(sinceHead.files.map(\.path) == ["b.txt"])
            await #expect(throws: ReviewError.noStartCommit) {
                try await review.changes(root: repo.url, base: .sessionStart, startCommit: nil)
            }
            await #expect(throws: ReviewError.noStartCommit) {
                try await review.changes(root: repo.url, base: .sessionStart, startCommit: String(repeating: "a", count: 40))
            }
        }
    }

    @Test func upstreamBase() async throws {
        try await withRepo { upstream in
            try upstream.write("a.txt", "1\n")
            try upstream.commitAll()
            let clone = try GitRepo()
            defer { clone.remove() }
            try clone.git("remote", "add", "origin", upstream.path)
            try clone.git("fetch", "-q", "origin")
            await #expect(throws: ReviewError.noUpstream) {
                try await review.changes(root: clone.url, base: .upstream, startCommit: nil)
            }
            try clone.git("checkout", "-q", "-b", "work", "--track", "origin/main")
            let base = clone.head
            try clone.write("a.txt", "2\n")
            try clone.commitAll()
            let listing = try await review.changes(root: clone.url, base: .upstream, startCommit: nil)
            #expect(listing.baseCommit == base)
            #expect(listing.files.map(\.path) == ["a.txt"])
        }
    }

    @Test func notARepository() async throws {
        let dir = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-nogit-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: ReviewError.notARepository) {
            try await review.changes(root: dir, base: .head, startCommit: nil)
        }
    }

    @Test func subdirectorySessionsSeeTheirOwnPathsOnly() async throws {
        try await withRepo { repo in
            try repo.write("app/x.txt", "1\n")
            try repo.write("other.txt", "1\n")
            try repo.commitAll()
            try repo.write("app/x.txt", "2\n")
            try repo.write("other.txt", "2\n")
            try repo.write("app/new.txt", "n\n")
            let listing = try await review.changes(root: repo.url.appendingPathComponent("app"), base: .head, startCommit: nil)
            #expect(listing.files.map(\.path) == ["x.txt", "new.txt"])
        }
    }

    @Test func listsAreCutAtTheFileLimit() async throws {
        try await withRepo { repo in
            for index in 0..<(ReviewLimits.maxFiles + 3) {
                try repo.write("f\(index).txt", "x\n")
            }
            let listing = try await review.changes(root: repo.url, base: .head, startCommit: nil)
            #expect(listing.files.count == ReviewLimits.maxFiles)
            #expect(listing.totalFiles == ReviewLimits.maxFiles + 3)
        }
    }

    // MARK: - Fake git

    func fake(_ respond: @escaping @Sendable ([String]) throws -> ProcessResult) -> ChangeReview {
        ChangeReview(git: URL(fileURLWithPath: "/usr/bin/git"), runner: FakeGit(respond: respond))
    }

    static let head = String(repeating: "a", count: 40)

    /// Answers rev-parse like a repository at `head`, and `diff`/`ls-files` from `other`.
    static func repository(_ other: @escaping @Sendable ([String]) throws -> ProcessResult) -> @Sendable ([String]) throws -> ProcessResult {
        { args in
            let command = FakeGit.command(args)
            switch command.first {
            case "rev-parse": return FakeGit.ok(command.contains("--is-inside-work-tree") ? "true\n" : head + "\n")
            default: return try other(command)
            }
        }
    }

    @Test func outputTooLargeMeansTooManyChanges() async {
        let review = fake(Self.repository { _ in throw ProcessRunnerError.outputTooLarge })
        await #expect(throws: ReviewError.tooManyChanges) {
            try await review.changes(root: URL(fileURLWithPath: "/r"), base: .head, startCommit: nil)
        }
    }

    @Test func gitFailures() async {
        let failing = fake(Self.repository { _ in ProcessResult(status: 128, stdout: Data(), stderr: Data("fatal".utf8)) })
        await #expect(throws: ReviewError.gitFailed) {
            try await failing.changes(root: URL(fileURLWithPath: "/r"), base: .head, startCommit: nil)
        }
        let timedOut = fake(Self.repository { _ in throw ProcessRunnerError.timedOut })
        await #expect(throws: ReviewError.gitFailed) {
            try await timedOut.changes(root: URL(fileURLWithPath: "/r"), base: .head, startCommit: nil)
        }
        let badMergeBase = fake(Self.repository { _ in FakeGit.ok("not-a-commit\n") })
        await #expect(throws: ReviewError.noUpstream) {
            try await badMergeBase.changes(root: URL(fileURLWithPath: "/r"), base: .upstream, startCommit: nil)
        }
        let badHead = fake { _ in FakeGit.ok("true but no id") }
        #expect(await badHead.head(root: URL(fileURLWithPath: "/r")) == nil)
    }

    @Test func perFileDiffFailures() async throws {
        let listing = GitChangeParserTests.z([":100644 100644 a b M", "x.txt", "1\t1\tx.txt"])
        func review(diff: @escaping @Sendable () throws -> ProcessResult) -> ChangeReview {
            fake(Self.repository { command in
                if command.first == "ls-files" { return FakeGit.ok("") }
                return command.contains("--raw") ? ProcessResult(status: 0, stdout: listing, stderr: Data()) : try diff()
            })
        }
        let root = URL(fileURLWithPath: "/r")
        let huge = try await review { throw ProcessRunnerError.outputTooLarge }
            .fileDiff(sessionId: "s", root: root, path: "x.txt", base: .head, startCommit: nil, reader: reader)
        #expect(huge.tooLarge)
        let big = try await review { FakeGit.ok("diff --git a/x.txt b/x.txt\n" + String(repeating: "x", count: ReviewLimits.maxDiffBytes)) }
            .fileDiff(sessionId: "s", root: root, path: "x.txt", base: .head, startCommit: nil, reader: reader)
        #expect(big.tooLarge)
        await #expect(throws: ReviewError.gitFailed) {
            try await review { throw ProcessRunnerError.timedOut }
                .fileDiff(sessionId: "s", root: root, path: "x.txt", base: .head, startCommit: nil, reader: reader)
        }
    }

    @Test func overlongPathsAreNotListed() async throws {
        let long = String(repeating: "d/", count: ReviewLimits.maxPathBytes / 2) + "x"
        let listing = GitChangeParserTests.z([":100644 100644 a b M", long, ":100644 100644 a b M", "ok"])
        let review = fake(Self.repository { command in
            FakeGit.ok(command.first == "ls-files" ? "" : String(decoding: listing, as: UTF8.self))
        })
        let result = try await review.changes(root: URL(fileURLWithPath: "/r"), base: .head, startCommit: nil)
        #expect(result.files.map(\.path) == ["ok"])
    }

    @Test func errorMessages() {
        let errors: [ReviewError] = [.notARepository, .noStartCommit, .noUpstream, .gitFailed, .tooManyChanges]
        #expect(Set(errors.map(\.message)).count == errors.count)
    }

    // MARK: One file's patch is of that file only

    static let secret = "TOKEN=placeholder-secret"

    func diff(_ repo: GitRepo, _ path: String) async throws -> FileDiff {
        try await review.fileDiff(sessionId: "s", root: repo.url, path: path, base: .head, startCommit: nil, reader: reader)
    }

    func text(_ diff: FileDiff) -> String {
        diff.hunks.flatMap(\.lines).map(\.text).joined(separator: "\n")
    }

    @Test func aFileThatBecameAFolderShowsNothingOfTheFilesInIt() async throws {
        try await withRepo { repo in
            try repo.write("conf", "one\ntwo\n")
            try repo.commitAll()
            try FileManager.default.removeItem(at: repo.url.appendingPathComponent("conf"))
            try repo.write("conf/.env", Self.secret + "\n")
            try repo.write("conf/app.txt", "app\n")
            try repo.git("add", "-A")
            // The plant works: git's patch for the path `conf` holds the files under it.
            #expect(try repo.git("diff", "HEAD", "--", "conf").contains(Self.secret))
            let listing = try await review.changes(root: repo.url, base: .head, startCommit: nil)
            #expect(Set(listing.files.map(\.path)) == ["conf", "conf/.env", "conf/app.txt"])
            // The file's own deletion is shown; nothing of the files under it; the note says so.
            let own = try await diff(repo, "conf")
            #expect(own.refusal == nil && !own.binary && own.note == "Changes to other files under this path are not shown.")
            #expect(own.hunks.flatMap(\.lines) == [DiffHunkLine(kind: .removed, text: "one"), DiffHunkLine(kind: .removed, text: "two")])
            // The files under it are still shown one by one, without a note, the secret never.
            let app = try await diff(repo, "conf/app.txt")
            #expect(text(app) == "app" && app.note == nil)
            #expect(try await diff(repo, "conf/.env").refusal == ReviewFileReader.sensitive)
        }
    }

    @Test func aFileRenamedIntoAFolderOfItsNameShowsNothingOfItsNeighbours() async throws {
        let body = (1...20).map { "line \($0)\n" }.joined()
        func renamed(_ repo: GitRepo) throws {
            try repo.write("conf", body)
            try repo.commitAll()
            try repo.git("mv", "conf", "moved")
            try FileManager.default.createDirectory(at: repo.url.appendingPathComponent("conf"), withIntermediateDirectories: true)
            try repo.git("mv", "moved", "conf/app.txt")
        }
        try await withRepo { repo in
            try renamed(repo)
            try repo.write("conf/app.txt", body + "more\n")
            try repo.write("conf/.env", Self.secret + "\n")
            try repo.git("add", "-A")
            #expect(try repo.git("diff", "HEAD", "--find-renames", "--", "conf", "conf/app.txt").contains(Self.secret))
            let listing = try await review.changes(root: repo.url, base: .head, startCommit: nil)
            #expect(listing.files.first { $0.path == "conf/app.txt" }?.oldPath == "conf")
            let own = try await diff(repo, "conf/app.txt")
            #expect(own.refusal == nil && own.note == ChangeReview.otherFilesNote)
            #expect(own.hunks.flatMap(\.lines).filter { $0.kind != .context } == [DiffHunkLine(kind: .added, text: "more")])
            #expect(!text(own).contains("TOKEN"))
        }
        // The rename alone is of one file: it is shown, with no note.
        try await withRepo { repo in
            try renamed(repo)
            try repo.write("conf/app.txt", body + "more\n")
            let alone = try await diff(repo, "conf/app.txt")
            #expect(alone.refusal == nil && alone.note == nil && text(alone).hasSuffix("line 20\nmore"))
        }
    }

    @Test func aLargeFileBesideItDoesNotHideAFilesOwnDiff() async throws {
        try await withRepo { repo in
            try repo.write("conf", "one\ntwo\n")
            try repo.commitAll()
            try FileManager.default.removeItem(at: repo.url.appendingPathComponent("conf"))
            try repo.write("conf/big.txt", String(repeating: "x\n", count: ReviewLimits.maxDiffBytes))
            try repo.git("add", "-A")
            let own = try await diff(repo, "conf")
            #expect(!own.tooLarge && own.note == ChangeReview.otherFilesNote)
            #expect(own.hunks.flatMap(\.lines).map(\.text) == ["one", "two"])
            // The large file itself is still too large, and a large own section still is.
            #expect(try await diff(repo, "conf/big.txt").tooLarge)
        }
        try await withRepo { repo in
            try repo.write("conf", String(repeating: "y\n", count: ReviewLimits.maxDiffBytes))
            try repo.commitAll()
            try FileManager.default.removeItem(at: repo.url.appendingPathComponent("conf"))
            try repo.write("conf/small.txt", "s\n")
            try repo.git("add", "-A")
            let own = try await diff(repo, "conf")
            #expect(own.tooLarge && own.hunks.isEmpty && own.note == ChangeReview.otherFilesNote)
        }
    }

    @Test func aChangeOfModeOnlySaysSo() async throws {
        try await withRepo { repo in
            try repo.git("config", "core.fileMode", "true")
            try repo.write("run.sh", "echo hi\n")
            try repo.write("both.sh", "echo one\n")
            try repo.commitAll()
            let url = repo.url
            #expect(chmod(url.appendingPathComponent("run.sh").path, 0o755) == 0)
            #expect(chmod(url.appendingPathComponent("both.sh").path, 0o755) == 0)
            try repo.write("both.sh", "echo two\n")
            #expect(chmod(url.appendingPathComponent("both.sh").path, 0o755) == 0)
            let listing = try await review.changes(root: url, base: .head, startCommit: nil)
            #expect(listing.files.first { $0.path == "run.sh" } == ChangedFile(path: "run.sh", status: .modified, added: 0, removed: 0))
            let mode = try await diff(repo, "run.sh")
            #expect(mode.hunks.isEmpty && mode.note == "The file's mode changed; its content did not." && mode.refusal == nil)
            #expect(try ReviewReadTools.describe(mode).get() == "(The file's mode changed; its content did not.)")
            // A file whose content changed too shows its hunks and needs no note.
            let both = try await diff(repo, "both.sh")
            #expect(both.note == nil && both.hunks.count == 1)
        }
    }

    @Test func aSubmoduleIsOneLineWhateverTheRepositoryConfigures() async throws {
        let inner = try GitRepo()
        defer { inner.remove() }
        try inner.write(".env", "TOKEN=old\n")
        try inner.commitAll()
        try await withRepo { repo in
            try repo.git("-c", "protocol.file.allow=always", "submodule", "add", "-q", inner.path, "sub")
            try repo.commitAll()
            try repo.git("config", "diff.submodule", "diff")
            let sub = GitRepo.existing(repo.url.appendingPathComponent("sub"))
            try sub.git("config", "user.email", "test@example.com")
            try sub.git("config", "user.name", "Test")
            try sub.write(".env", Self.secret + "\n")
            try sub.commitAll("bump")
            // The plant works: with the repository's own setting, git prints the file in the submodule.
            #expect(try repo.git("diff", "HEAD", "--", "sub").contains(Self.secret))
            let listing = try await review.changes(root: repo.url, base: .head, startCommit: nil)
            #expect(listing.files.map(\.path) == ["sub"])
            let bump = try await diff(repo, "sub")
            #expect(bump.refusal == nil && bump.note == nil)
            #expect(bump.hunks.flatMap(\.lines).map(\.kind) == [.removed, .added])
            #expect(bump.hunks.flatMap(\.lines).allSatisfy { $0.text.hasPrefix("Subproject commit ") })
        }
    }

    @Test func namesGitQuotesAndPrefixesTheRepositorySetsStillMatch() async throws {
        try await withRepo { repo in
            let names = ["sp ace.txt", "é😀.txt", "q\"uote.txt", "tab\there.txt", "back\\slash.txt", "new\nline.txt", "dir/in ner.txt"]
            for name in names { try repo.write(name, "old\n") }
            try repo.commitAll()
            for name in names { try repo.write(name, "new \(name.count)\n") }
            // Settings that change the header's prefixes do not reach the review.
            try repo.git("config", "diff.mnemonicPrefix", "true")
            try repo.git("config", "diff.noprefix", "true")
            for name in names {
                let changed = try await diff(repo, name)
                #expect(changed.refusal == nil && changed.note == nil, "\(name)")
                #expect(changed.hunks.first?.lines.map(\.kind) == [.removed, .added], "\(name)")
            }
        }
    }

    @Test func aPatchWithNoHeaderOfItsFileShowsNothing() async throws {
        try await withRepo { repo in
            try repo.write("a.txt", "one\n")
            try repo.commitAll()
            try repo.write("a.txt", "two\n")
            let real = ChangeReview()
            let headless = ChangeReview(runner: FakeGit { args in
                let command = FakeGit.command(args)
                guard command.contains("-U3") else { return try Self.passThrough(real, args) }
                return ProcessResult(status: 0, stdout: Data("@@ -1 +1 @@\n-one\n+\(Self.secret)\n".utf8), stderr: Data())
            })
            let empty = try await headless.fileDiff(
                sessionId: "s", root: repo.url, path: "a.txt", base: .head, startCommit: nil, reader: reader)
            #expect(empty.hunks.isEmpty && empty.note == ChangeReview.otherFilesNote && empty.refusal == nil)
        }
    }

    /// Runs `args` with the real git, synchronously (a fake's answer for the calls it does not replace).
    static func passThrough(_ review: ChangeReview, _ args: [String]) throws -> ProcessResult {
        let process = Process()
        process.executableURL = review.git
        process.arguments = args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessResult(status: process.terminationStatus, stdout: data, stderr: Data())
    }

    @Test func standardRunner() {
        let review = ChangeReview()
        #expect(review.git.path == "/usr/bin/git")
    }
}
