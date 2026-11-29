import Foundation

/// How git's output becomes what a tool returns. Everything git prints was written by the
/// repository (names, subjects, messages, file content): it is cleaned and cut here, and it
/// is still untrusted text for the model.
extension SupervisorGit {
    static let cutMark = "\n(cut)"
    private static let unit: Character = "\u{1f}"
    private static let record: Character = "\u{1e}"
    private static let newline = UInt8(ascii: "\n")

    /// `text` in at most `maxBytes` UTF-8 bytes, ending in "(cut)" when something was left out.
    static func cut(_ text: String, maxBytes: Int, alreadyCut: Bool = false) -> String {
        guard alreadyCut || text.utf8.count > maxBytes else { return text }
        return SupervisorText.bounded(text, maxBytes: maxBytes - cutMark.utf8.count) + cutMark
    }

    private static func line(_ text: some StringProtocol, _ maxBytes: Int = 200) -> String {
        SupervisorText.line(String(text), maxBytes: maxBytes)
    }

    private static func fields(_ line: Substring, _ count: Int) -> [Substring]? {
        let fields = line.split(separator: unit, maxSplits: count - 1, omittingEmptySubsequences: false)
        return fields.count == count ? fields : nil
    }

    /// The non-empty lines of `raw`, split at every LF byte (a CR before it stays in the line,
    /// where a Character split would take CR LF for one character and miss the break).
    private static func lines(_ raw: String) -> [Substring] {
        raw.utf8.split(separator: newline).map { Substring($0) }
    }

    private static func more(_ total: Int, _ shown: Int) -> [String] {
        total > shown ? ["(\(total - shown) more not listed)"] : []
    }

    // MARK: - Log

    static func logText(_ raw: String, skip: Int) -> String {
        let lines = lines(raw).dropFirst(skip).compactMap { entry -> String? in
            guard let fields = fields(entry, 4) else { return nil }
            return [line(fields[0], 64), line(fields[1], 32), line(fields[2], 80), line(fields[3])].joined(separator: " ")
        }
        return lines.isEmpty ? "(no commits)" : cut(lines.joined(separator: "\n"), maxBytes: maxListBytes)
    }

    // MARK: - One commit

    /// The header, the message and the file counts of `commitFormat` followed by `--numstat`.
    static func commitText(_ raw: String) throws(Failure) -> String {
        guard let end = raw.lastIndex(of: record), let fields = fields(raw[..<end], 4) else { throw .unavailable(unreadable) }
        let message = SupervisorText.clean(String(fields[3]), maxBytes: Int.max).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = [
            "commit " + line(fields[0], 64), "author " + line(fields[2], 80), "date " + line(fields[1], 40), "",
            cut(message, maxBytes: maxMessageBytes), "",
        ] + statLines(String(raw[raw.index(after: end)...]))
        return cut(lines.joined(separator: "\n"), maxBytes: maxListBytes)
    }

    /// `--numstat` lines as "name | +added -deleted" ("binary" for a binary file), at most
    /// `maxStatFiles`, then the count. A name git quoted stays quoted.
    static func statLines(_ raw: String) -> [String] {
        let files = lines(raw).compactMap { entry -> String? in
            let fields = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, !fields[2].isEmpty else { return nil }
            let counts = fields[0] == "-" ? "binary" : "+\(line(fields[0], 12)) -\(line(fields[1], 12))"
            return line(fields[2]) + " | " + counts
        }
        guard !files.isEmpty else { return ["(no files changed)"] }
        let hidden = files.count > maxStatFiles ? " (\(files.count - maxStatFiles) not listed)" : ""
        return files.prefix(maxStatFiles) + ["\(files.count) file\(files.count == 1 ? "" : "s") changed" + hidden]
    }

    // MARK: - One file's patch

    /// The patch in `raw`, when it is of `path` and of nothing else. Git printed `raw` for a
    /// pathspec, and a pathspec that names a folder matches every file under it: so the
    /// output must hold exactly one `diff --…` header, byte for byte one of those git writes
    /// for `path`. Anything else is refused without showing a line of it.
    static func patch(_ raw: String, of path: String) throws(Failure) -> String {
        let marker = Array("diff --".utf8)
        let headers = raw.utf8.split(separator: newline, omittingEmptySubsequences: false).filter { $0.starts(with: marker) }
        guard let header = headers.first else { return "(no changes to that path)" }
        guard headers.count == 1, patchHeaders(path).contains(where: { header.elementsEqual($0.utf8) }) else {
            throw .unavailable(notOneFile)
        }
        // Clean no more than could be shown; a scalar split by this cut is far past the output's end.
        let body = raw.utf8[header.startIndex...]
        let window = body.prefix(maxPatchBytes * 4)
        let text = SupervisorText.clean(String(decoding: window, as: UTF8.self), maxBytes: Int.max)
        return cut(text, maxBytes: maxPatchBytes, alreadyCut: window.count < body.count)
    }

    /// Every header line git writes for a patch of exactly `path`: with the `a/` and `b/`
    /// prefixes or none (`diff.noprefix`), as a merge's combined diff, and with the name in
    /// git's quoted form (with `core.quotePath` on or off).
    static func patchHeaders(_ path: String) -> [String] {
        let names: [(String) -> String] = [
            { $0 + path },
            { "\"" + quoted($0 + path, highBytes: false) + "\"" },
            { "\"" + quoted($0 + path, highBytes: true) + "\"" },
        ]
        return names.flatMap { name in
            ["diff --git \(name("a/")) \(name("b/"))", "diff --git \(name("")) \(name(""))", "diff --cc \(name(""))", "diff --combined \(name(""))"]
        }
    }

    /// `name` as git writes it inside double quotes: `"` escaped, and with `highBytes` every
    /// byte above ASCII as three octal digits. (A checked path holds no backslash and no
    /// control character.)
    static func quoted(_ name: String, highBytes: Bool) -> String {
        var output: [UInt8] = []
        for byte in name.utf8 {
            if byte == UInt8(ascii: "\"") {
                output += Array("\\\"".utf8)
            } else if highBytes, byte >= 0x80 {
                output += Array("\\".utf8) + Array(String(byte, radix: 8).utf8)
            } else {
                output.append(byte)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: - A branch against its base

    static func directNote(_ base: String) -> String {
        "compared with \(base) itself: changes made only on \(base) show reversed"
    }

    /// Each commit of `%H%x1f%P` with its parents.
    static func commits(_ raw: String) -> [(id: Substring, parents: [Substring])] {
        lines(raw).compactMap { entry in
            fields(entry, 2).map { ($0[0], $0[1].split(separator: " ")) }
        }
    }

    /// The one commit outside `ahead` that a commit of `ahead` has as a parent: where HEAD
    /// left its base. It is the merge base when it is the only such commit. Nil when there
    /// are several or none, when the list was cut at `maxBaseCommits`, or when git printed
    /// something that is not an object id.
    static func forkPoint(_ ahead: [(id: Substring, parents: [Substring])]) -> String? {
        guard ahead.count < maxBaseCommits else { return nil }
        let own = Set(ahead.map(\.id))
        let outside = Set(ahead.flatMap(\.parents)).subtracting(own)
        guard outside.count == 1, let point = outside.first, [40, 64].contains(point.utf8.count),
              point.utf8.allSatisfy({ UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0 || UInt8(ascii: "a")...UInt8(ascii: "f") ~= $0 })
        else { return nil }
        return String(point)
    }

    // MARK: - Branches and worktrees

    static func branchesText(_ raw: String) -> String {
        let branches = lines(raw).compactMap { fields($0, 6) }
        // Newest first; a branch whose date git did not print as a number goes last.
        let sorted = branches.enumerated().sorted { left, right in
            let (a, b) = (Int(left.element[4]) ?? Int.min, Int(right.element[4]) ?? Int.min)
            return a == b ? left.offset < right.offset : a > b
        }
        let lines = sorted.prefix(maxBranches).map { _, branch in
            let upstream = branch[1].isEmpty ? "no upstream" : line(branch[1] + (branch[2].isEmpty ? "" : " " + branch[2]))
            return [line(branch[0]), upstream, line(branch[3], 32), line(branch[5])].joined(separator: " · ")
        }
        return lines.isEmpty ? "(no branches)" : (lines + more(branches.count, maxBranches)).joined(separator: "\n")
    }

    static func worktreesText(_ raw: String, home: String, owners: [String: String]) -> String {
        let trees = lines(raw).compactMap { fields($0, 3) }.filter { !$0[2].isEmpty }
        let lines = trees.prefix(maxWorktrees).map { tree in
            let path = String(tree[2])
            let owner = owners[URL(fileURLWithPath: path).lastPathComponent].map { ["session " + line($0)] } ?? []
            return ([line(tilde(path, home: home), 400), line(tree[0]), line(tree[1], 64)] + owner).joined(separator: " · ")
        }
        return lines.isEmpty
            ? "(no worktree has a branch checked out)" : (lines + more(trees.count, maxWorktrees)).joined(separator: "\n")
    }

    /// `path` with the user's home folder written as `~`.
    static func tilde(_ path: String, home: String) -> String {
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
