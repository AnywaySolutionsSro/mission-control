import Foundation
import MCProtocol

/// What `git status --porcelain=v2 --branch -z` says about a checkout.
struct GitStatusSummary: Equatable, Sendable {
    /// For display (sanitized).
    var branch: String?
    /// Exactly as git printed it: the only form ever passed back to git, and only when
    /// `BranchName.isSafe` accepts it.
    var rawBranch: String?
    var headSha: String?
    var upstream: String?
    var ahead = 0
    var behind = 0
    var changedFiles = 0
}

/// Parses git's machine-readable output. Everything is untrusted (a branch or a commit
/// subject can hold anything): display text is sanitized and bounded here, and fields that
/// do not have the expected shape are dropped.
enum GitOutputParser {
    static let maxName = 120
    static let maxSubject = 160
    static let maxAuthor = 60
    static let shortShaLength = 12

    static func status(_ output: String) -> GitStatusSummary {
        var summary = GitStatusSummary()
        var skipNext = false
        for entry in output.split(separator: "\0", omittingEmptySubsequences: true) {
            if skipNext {
                skipNext = false
                continue
            }
            if entry.hasPrefix("# ") {
                header(entry.dropFirst(2), into: &summary)
                continue
            }
            switch entry.first {
            case "1", "u", "?":
                summary.changedFiles += 1
            case "2":
                // A rename or copy: its original path follows as the next entry.
                summary.changedFiles += 1
                skipNext = true
            default:
                continue
            }
        }
        return summary
    }

    private static func header(_ line: Substring, into summary: inout GitStatusSummary) {
        let parts = line.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return }
        let value = String(parts[1])
        switch parts[0] {
        case "branch.oid":
            summary.headSha = CommitHash.isValid(value) ? String(value.prefix(shortShaLength)) : nil
        case "branch.head":
            summary.rawBranch = value == "(detached)" ? nil : value
            summary.branch = summary.rawBranch.map(name)
        case "branch.upstream":
            summary.upstream = name(value)
        case "branch.ab":
            let counts = value.split(separator: " ")
            guard counts.count == 2 else { return }
            summary.ahead = count(counts[0], sign: "+")
            summary.behind = count(counts[1], sign: "-")
        default:
            return
        }
    }

    private static func count(_ text: Substring, sign: Character) -> Int {
        guard text.first == sign, let value = Int(text.dropFirst()), value >= 0 else { return 0 }
        return value
    }

    static func name(_ raw: String) -> String {
        TextSanitizer.plain(raw, maxLength: maxName)
    }

    /// `git log` in `GitCommands.log`'s format, newest first.
    static func commits(_ output: String) -> [GitCommit] {
        output.split(separator: GitCommands.recordSeparator).compactMap { record in
            let fields = record.trimmingCharacters(in: .newlines).split(
                separator: GitCommands.fieldSeparator, omittingEmptySubsequences: false)
            guard fields.count == 4, let seconds = TimeInterval(fields[3]), !fields[0].isEmpty,
                  fields[0].unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) })
            else { return nil }
            return GitCommit(
                sha: String(fields[0].prefix(shortShaLength)),
                subject: TextSanitizer.plain(String(fields[1]), maxLength: maxSubject),
                author: TextSanitizer.plain(String(fields[2]), maxLength: maxAuthor),
                date: Date(timeIntervalSince1970: seconds)
            )
        }
    }

    /// `rev-list --count`: a non-negative number, else nil.
    static func number(_ output: String) -> Int? {
        Int(output.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 >= 0 ? $0 : nil }
    }

    /// The last non-empty line of a tool's output, sanitized for a one-line message.
    static func lastLine(_ output: String, maxLength: Int = 200) -> String {
        let line = output.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return TextSanitizer.plain(String(line ?? ""), maxLength: maxLength)
    }
}
