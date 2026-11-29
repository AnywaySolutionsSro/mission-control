import Foundation
import MCProtocol

/// Parses `git diff --raw --numstat -z` and `git diff -U3` output. Names come NUL-separated
/// and verbatim (a newline or control character in a name is just a byte), so nothing is
/// unquoted; hunk bodies are consumed by the counts in their headers, so a content line
/// that looks like a header can never start a new file or hunk.
enum GitChangeParser {
    // MARK: - Change list

    /// The changed files, in git's order, with their line counts joined by path.
    static func changes(_ output: Data) -> [ChangedFile] {
        let tokens = output.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var entries: [(status: ChangeStatus, path: String, oldPath: String?)] = []
        var stats: [String: (added: Int?, removed: Int?, binary: Bool)] = [:]
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if token.isEmpty { continue }
            if token.hasPrefix(":") {
                // Non-empty: the token starts with ":".
                let code = token.split(separator: " ").last!.first!
                let names = code == "R" || code == "C" ? 2 : 1
                guard index + names <= tokens.count else { break }
                let path = tokens[index + names - 1]
                entries.append((status(code), path, names == 2 ? tokens[index] : nil))
                index += names
                continue
            }
            let parts = token.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            var path = String(parts[2])
            if path.isEmpty {
                // A rename: "a\tr\t" then the old and the new name.
                guard index + 2 <= tokens.count else { break }
                path = tokens[index + 1]
                index += 2
            }
            let binary = parts[0] == "-" && parts[1] == "-"
            stats[path] = (Int(parts[0]), Int(parts[1]), binary)
        }
        return entries.map { entry in
            let stat = stats[entry.path]
            let binary = stat?.binary ?? false
            return ChangedFile(
                path: entry.path, oldPath: entry.oldPath, status: entry.status,
                added: binary ? nil : stat?.added, removed: binary ? nil : stat?.removed, binary: binary
            )
        }
    }

    static func status(_ code: Character) -> ChangeStatus {
        switch code {
        case "A": .added
        case "M": .modified
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "T": .typeChanged
        case "U": .unmerged
        default: .unknown
        }
    }

    /// `git ls-files -z` output: one name per NUL.
    static func names(_ output: Data) -> [String] {
        output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - Patch

    private static let headerMarker = Array("diff --".utf8)

    /// The sections of the one file called `names` (its path, and before it the old path of
    /// a rename) in a patch git printed for those names as pathspecs, and whether the patch
    /// held anything else. A pathspec that names a folder matches every file under it: when
    /// a file became a folder, or was renamed into a folder of its own name, the output holds
    /// the files under that folder too.
    ///
    /// The patch is cut into sections at the lines that start with `diff --`. A section is
    /// the file's own only when that line is, byte for byte, a header git writes for these
    /// names (`headers(for:)`). Every other section, and anything before the first header,
    /// is left out. `others` says that another file's section was left out, or that the
    /// patch had content and no header at all.
    static func sections(_ output: Data, of names: [String]) -> (own: Data, others: Bool) {
        let expected = Set(headers(for: names).map { Array($0.utf8) })
        let newline = UInt8(ascii: "\n")
        var own = Data()
        var keeping = false
        var headed = false
        var foreign = false
        var loose = false
        for line in output.split(separator: newline, omittingEmptySubsequences: false) {
            if line.starts(with: headerMarker) {
                keeping = expected.contains(Array(line))
                headed = true
                foreign = foreign || !keeping
            }
            if keeping {
                own.append(contentsOf: line)
                own.append(newline)
            } else if !headed, !line.isEmpty {
                loose = true
            }
        }
        // Lines git prints before a file's header (an unmerged path) are no other file's.
        return (own, foreign || (loose && !headed))
    }

    /// The hunks of the file's own sections (`sections(_:of:)`), which alone are parsed.
    static func patch(_ output: Data, of names: [String]) -> (hunks: [DiffHunk], binary: Bool, others: Bool) {
        let cut = sections(output, of: names)
        let parsed = patch(cut.own)
        return (parsed.hunks, parsed.binary, cut.others)
    }

    /// Whether a file's own sections say its mode changed (`old mode`, `new mode`).
    static func modeChanged(_ own: Data) -> Bool {
        own.split(separator: UInt8(ascii: "\n")).contains { $0.starts(with: Array("old mode ".utf8)) }
    }

    /// Every `diff --git` line git writes for a patch between two of `names`, given the
    /// `a/` and `b/` prefixes and `core.quotePath=true` that `ChangeReview` sets.
    static func headers(for names: [String]) -> [String] {
        names.flatMap { old in names.map { new in "diff --git \(quoted("a/" + old)) \(quoted("b/" + new))" } }
    }

    /// `name` as git prints it with `core.quotePath=true`: as it is, or, when it holds a
    /// control character, a double quote, a backslash or a byte above ASCII, in double quotes
    /// with C escapes and three octal digits for every other such byte.
    static func quoted(_ name: String) -> String {
        let escapes: [UInt8: String] = [7: "a", 8: "b", 9: "t", 10: "n", 11: "v", 12: "f", 13: "r", 0x22: "\"", 0x5C: "\\"]
        var needsQuotes = false
        var output = ""
        for byte in name.utf8 {
            if let escape = escapes[byte] {
                output += "\\" + escape
            } else if byte < 0x20 || byte >= 0x7F {
                let octal = String(byte, radix: 8)
                output += "\\" + String(repeating: "0", count: 3 - octal.count) + octal
            } else {
                output.unicodeScalars.append(Unicode.Scalar(byte))
                continue
            }
            needsQuotes = true
        }
        return needsQuotes ? "\"" + output + "\"" : output
    }

    /// The hunks of a one-file patch, and whether git called the file binary. It does not
    /// look at which file the patch is of: `patch(_:of:)` does, and hands it one file's sections.
    static func patch(_ output: Data) -> (hunks: [DiffHunk], binary: Bool) {
        let lines = output.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        var hunks: [DiffHunk] = []
        var binary = false
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            if line.starts(with: Array("Binary files ".utf8)) || line.starts(with: Array("GIT binary patch".utf8)) {
                binary = true
                continue
            }
            guard let header = HunkHeader(line) else { continue }
            var body: [DiffHunkLine] = []
            var old = header.oldCount
            var new = header.newCount
            while index < lines.count, old > 0 || new > 0 || lines[index].first == UInt8(ascii: "\\") {
                let content = lines[index]
                let kind = kind(of: content.first)
                if kind == .added || kind == .context { new -= 1 }
                if kind == .removed || kind == .context { old -= 1 }
                body.append(DiffHunkLine(kind: kind, text: ReviewText.line(String(decoding: content.dropFirst(), as: UTF8.self))))
                index += 1
            }
            hunks.append(DiffHunk(
                oldStart: header.oldStart, oldCount: header.oldCount, newStart: header.newStart,
                newCount: header.newCount, section: header.section, lines: body))
        }
        return (hunks, binary)
    }

    /// A blank line inside a hunk is an empty context line (`diff.suppressBlankEmpty`).
    static func kind(of marker: UInt8?) -> DiffHunkLine.Kind {
        switch marker {
        case UInt8(ascii: "+"): .added
        case UInt8(ascii: "-"): .removed
        case UInt8(ascii: "\\"): .noNewline
        default: .context
        }
    }
}

/// `@@ -a[,b] +c[,d] @@ section`.
struct HunkHeader: Equatable {
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let section: String

    init?(_ bytes: some Collection<UInt8>) {
        let line = String(decoding: bytes, as: UTF8.self)
        guard line.hasPrefix("@@ -") else { return nil }
        let rest = line.dropFirst(4)
        guard let plus = rest.range(of: " +"), let close = rest.range(of: " @@", range: plus.upperBound..<rest.endIndex),
              let old = Self.range(rest[..<plus.lowerBound]), let new = Self.range(rest[plus.upperBound..<close.lowerBound])
        else { return nil }
        oldStart = old.start
        oldCount = old.count
        newStart = new.start
        newCount = new.count
        section = ReviewText.line(rest[close.upperBound...].drop { $0 == " " }, maxCharacters: 200)
    }

    /// "12,3" or "12" (a count of one).
    static func range(_ text: Substring) -> (start: Int, count: Int)? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let start = Int(parts[0]), start >= 0 else { return nil }
        guard parts.count == 2 else { return (start, 1) }
        guard let count = Int(parts[1]), count >= 0 else { return nil }
        return (start, count)
    }
}
