import Foundation
import MCProtocol

/// Why a session's changes cannot be listed.
public enum ReviewError: Error, Equatable, Sendable {
    case notARepository
    case noStartCommit
    case noUpstream
    case gitFailed
    case tooManyChanges

    public var message: String {
        switch self {
        case .notARepository: "not a git repository"
        case .noStartCommit: "the session's start commit is unknown"
        case .noUpstream: "the branch has no upstream"
        case .gitFailed: "git failed"
        case .tooManyChanges: "too many changes to list"
        }
    }
}

/// A session's changes in its directory (the project or its worktree) against a base,
/// computed with git. Every call is an argument array: no shell, no pager, no external
/// diff, no textconv, no fsmonitor hook, literal pathspecs, and paths relative to (and
/// limited to) the session's directory.
public struct ChangeReview: Sendable {
    /// The empty tree: the base before the first commit.
    public static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    public static let standardOutputLimit = 16 << 20

    let git: URL
    let runner: any ProcessRunning

    public init(
        git: URL = URL(fileURLWithPath: "/usr/bin/git"),
        runner: any ProcessRunning = SystemProcessRunner(timeout: .seconds(30), outputLimit: ChangeReview.standardOutputLimit)
    ) {
        self.git = git
        self.runner = runner
    }

    /// The listing of a session's changes.
    public struct Listing: Equatable, Sendable {
        /// The commit the changes are against (`emptyTree` before the first commit).
        public let baseCommit: String
        public let files: [ChangedFile]
        public let totalFiles: Int
    }

    // MARK: - git

    /// The options every call starts with.
    static func globalOptions(root: URL) -> [String] {
        [
            "--no-pager", "--literal-pathspecs", "--no-optional-locks",
            "-c", "core.quotePath=true", "-c", "diff.noprefix=false", "-c", "color.ui=false", "-c", "diff.submodule=short",
        ] + GitHardening.options + ["-C", root.path(percentEncoded: false)]
    }

    /// The options of every `git diff`. A submodule is one "Subproject commit" line, never
    /// the diff of the files in it, and names carry the `a/` and `b/` prefixes whatever the
    /// repository configures, so a patch's headers can be checked (`GitChangeParser.patch(_:of:)`).
    static let diffOptions = [
        "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "--relative", "--submodule=short",
        "--src-prefix=a/", "--dst-prefix=b/",
    ]

    /// What a file's diff says when git's patch for it also held other files, which are left out.
    public static let otherFilesNote = "Changes to other files under this path are not shown."
    /// What a file's diff says when only its mode changed, so it has no hunks.
    public static let modeChangedNote = "The file's mode changed; its content did not."

    /// stdout of a successful call. A call that fails to run or exits non-zero throws.
    func run(root: URL, _ command: [String]) async throws -> Data {
        let result = try await runner.run(git, Self.globalOptions(root: root) + command, stdin: nil)
        guard result.status == 0 else { throw ReviewError.gitFailed }
        return result.stdout
    }

    /// The commit `revision` names, or nil.
    func commit(root: URL, _ revision: String) async -> String? {
        guard let data = try? await run(root: root, ["rev-parse", "--verify", "--quiet", "--end-of-options", revision + "^{commit}"])
        else { return nil }
        let id = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ReviewStartStore.isCommitId(id) ? id : nil
    }

    /// HEAD's commit, recorded when a session starts.
    public func head(root: URL) async -> String? {
        await commit(root: root, "HEAD")
    }

    func isRepository(root: URL) async -> Bool {
        (try? await run(root: root, ["rev-parse", "--is-inside-work-tree"])).map {
            String(decoding: $0, as: UTF8.self).hasPrefix("true")
        } ?? false
    }

    /// The commit the working tree is compared with.
    func resolve(_ base: ReviewBase, root: URL, startCommit: String?) async throws(ReviewError) -> String {
        guard await isRepository(root: root) else { throw .notARepository }
        switch base {
        case .head:
            return await head(root: root) ?? Self.emptyTree
        case .sessionStart:
            guard let startCommit, let commit = await commit(root: root, startCommit) else { throw .noStartCommit }
            return commit
        case .upstream:
            guard let upstream = await commit(root: root, "@{upstream}"),
                  let data = try? await run(root: root, ["merge-base", "HEAD", upstream]) else { throw .noUpstream }
            let mergeBase = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard ReviewStartStore.isCommitId(mergeBase) else { throw .noUpstream }
            return mergeBase
        }
    }

    // MARK: - Changes

    /// Tracked changes (working tree and index against the base), then untracked files,
    /// at most `ReviewLimits.maxFiles` of them.
    public func changes(root: URL, base: ReviewBase, startCommit: String?) async throws(ReviewError) -> Listing {
        let commit = try await resolve(base, root: root, startCommit: startCommit)
        let tracked: Data
        let untracked: Data
        do {
            tracked = try await run(root: root, Self.diffOptions + ["--raw", "--numstat", "-z", commit, "--"])
            untracked = try await run(root: root, ["ls-files", "--others", "--exclude-standard", "-z", "--"])
        } catch ProcessRunnerError.outputTooLarge {
            throw .tooManyChanges
        } catch {
            throw .gitFailed
        }
        let files = GitChangeParser.changes(tracked)
            + GitChangeParser.names(untracked).map { ChangedFile(path: $0, status: .untracked) }
        let served = files.filter { $0.path.utf8.count <= ReviewLimits.maxPathBytes }
        return Listing(baseCommit: commit, files: Array(served.prefix(ReviewLimits.maxFiles)), totalFiles: served.count)
    }

    // MARK: - One file

    /// One listed file's hunks. Untracked files are read whole as one added hunk; binary,
    /// sensitive and oversized files come back without hunks and say why. When git's
    /// patch for the file also holds other files (the file became a folder), only the file's
    /// own sections are shown, and the diff's `note` says that the rest is not. Those
    /// sections alone are measured against `ReviewLimits.maxDiffBytes`.
    public func fileDiff(
        sessionId: String, root: URL, path: String, base: ReviewBase, startCommit: String?, reader: ReviewFileReader
    ) async throws(ReviewError) -> FileDiff {
        func answer(_ hunks: [DiffHunk] = [], binary: Bool = false, tooLarge: Bool = false, refusal: String? = nil) -> FileDiff {
            FileDiff(sessionId: sessionId, path: path, base: base, hunks: hunks, binary: binary, tooLarge: tooLarge, refusal: refusal)
        }
        guard ReviewFileReader.isValid(path) else { return answer(refusal: ReviewFileReader.invalidPath) }
        let listing = try await changes(root: root, base: base, startCommit: startCommit)
        guard let file = listing.files.first(where: { $0.path == path }) else { return answer(refusal: "unknown file") }
        let names = [file.oldPath, file.path].compactMap { $0 }
        if names.contains(where: ReviewFileReader.isSensitive) { return answer(refusal: ReviewFileReader.sensitive) }
        if file.binary { return answer(binary: true) }
        if file.status == .untracked { return untrackedDiff(file, root: root, reader: reader, answer: answer) }
        let patch: Data
        do {
            patch = try await run(root: root, Self.diffOptions + ["-U3", listing.baseCommit, "--"] + names)
        } catch ProcessRunnerError.outputTooLarge {
            return answer(tooLarge: true)
        } catch {
            throw .gitFailed
        }
        // Only the file's own sections count: a large file beside it does not hide its diff.
        let cut = GitChangeParser.sections(patch, of: names)
        let others = cut.others ? Self.otherFilesNote : nil
        guard cut.own.count <= ReviewLimits.maxDiffBytes else {
            return FileDiff(sessionId: sessionId, path: path, base: base, hunks: [], tooLarge: true, note: others)
        }
        let parsed = GitChangeParser.patch(cut.own)
        let modeOnly = parsed.hunks.isEmpty && !parsed.binary && GitChangeParser.modeChanged(cut.own)
        let notes = [modeOnly ? Self.modeChangedNote : nil, others].compactMap { $0 }
        return FileDiff(
            sessionId: sessionId, path: path, base: base, hunks: parsed.hunks, binary: parsed.binary,
            note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    private func untrackedDiff(
        _ file: ChangedFile, root: URL, reader: ReviewFileReader,
        answer: ([DiffHunk], Bool, Bool, String?) -> FileDiff
    ) -> FileDiff {
        switch reader.read(root: root, path: file.path, maxBytes: ReviewLimits.maxDiffBytes) {
        case .refused(let reason, _) where reason == ReviewFileReader.binary:
            return answer([], true, false, nil)
        case .refused(let reason, _) where reason == ReviewFileReader.tooLarge:
            return answer([], false, true, nil)
        case .refused(let reason, _):
            return answer([], false, false, reason)
        case .text(let lines, _):
            let body = lines.map { DiffHunkLine(kind: .added, text: ReviewText.line($0)) }
            let hunk = DiffHunk(oldStart: 0, oldCount: 0, newStart: body.isEmpty ? 0 : 1, newCount: body.count, section: "", lines: body)
            return answer(body.isEmpty ? [] : [hunk], false, false, nil)
        }
    }
}
