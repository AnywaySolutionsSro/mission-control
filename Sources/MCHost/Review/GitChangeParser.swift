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

    /// The hunks of a one-file patch, and whether git called the file binary.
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
