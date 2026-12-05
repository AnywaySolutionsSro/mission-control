import Foundation

// The review contract: a session's changes against a base, one file's diff, and a file's
// text. Paths travel exactly as git and the file system name them (relative to the
// session's directory) so they can be sent back; clients reveal them before drawing.
// Diff and file lines are sanitized on the host (`ReviewText.line`) and bounded.

/// What a session's changes are compared with.
public enum ReviewBase: String, Codable, Sendable, CaseIterable, Hashable {
    /// The working tree and index against HEAD.
    case head
    /// Against the commit that was HEAD when the session started.
    case sessionStart
    /// Against the merge base with the branch's upstream.
    case upstream

    /// A base from a newer peer reads as `.head`.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .head
    }
}

/// How a file changed. Letters follow `git status`.
public enum ChangeStatus: String, Codable, Sendable, Hashable {
    case added, modified, deleted, renamed, copied, typeChanged, unmerged, untracked
    /// A status from a newer peer.
    case unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    /// The one-letter badge: A, M, D, R, C, T, U, ?, or · for an unknown status.
    public var letter: String {
        switch self {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .typeChanged: "T"
        case .unmerged: "U"
        case .untracked: "?"
        case .unknown: "·"
        }
    }
}

/// One changed file in a session's change list.
public struct ChangedFile: Codable, Sendable, Hashable, Identifiable {
    public let path: String
    /// The path before a rename or copy.
    public let oldPath: String?
    public let status: ChangeStatus
    /// Lines added and removed; nil for binary and untracked files.
    public let added: Int?
    public let removed: Int?
    public let binary: Bool
    /// The diff is larger than the host serves; open the file instead.
    public let tooLarge: Bool

    public var id: String { path }

    public init(
        path: String, oldPath: String? = nil, status: ChangeStatus, added: Int? = nil, removed: Int? = nil,
        binary: Bool = false, tooLarge: Bool = false
    ) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.added = added
        self.removed = removed
        self.binary = binary
        self.tooLarge = tooLarge
    }
}

/// The answer to `listChanges`.
public struct ChangeList: Codable, Sendable, Hashable {
    public let sessionId: String
    public let base: ReviewBase
    /// The base commit's abbreviated id ("empty" before the first commit); nil on error.
    public let baseCommit: String?
    public let files: [ChangedFile]
    /// How many files changed in all; more than `files.count` when the list was cut.
    public let totalFiles: Int
    /// Why there is no list ("not a git repository", "no upstream"), if there is none.
    public let error: String?

    public init(
        sessionId: String, base: ReviewBase, baseCommit: String?, files: [ChangedFile], totalFiles: Int,
        error: String? = nil
    ) {
        self.sessionId = sessionId
        self.base = base
        self.baseCommit = baseCommit
        self.files = files
        self.totalFiles = totalFiles
        self.error = error
    }

    public var truncated: Bool { totalFiles > files.count }
}

/// One line of a hunk. Line numbers are derived from the hunk's start lines.
public struct DiffHunkLine: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, Hashable {
        case context, added, removed
        /// "\ No newline at end of file".
        case noNewline
    }

    public let kind: Kind
    public let text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// One `@@ -a,b +c,d @@` hunk.
public struct DiffHunk: Codable, Sendable, Hashable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    /// The text after the second `@@` (often the enclosing function), sanitized.
    public let section: String
    public let lines: [DiffHunkLine]

    public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, section: String, lines: [DiffHunkLine]) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.section = section
        self.lines = lines
    }

    /// `@@ -1,3 +1,4 @@` followed by the section, if any.
    public var header: String {
        let range = "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"
        return section.isEmpty ? range : range + " " + section
    }
}

/// The answer to `fileDiff`: the hunks, or why there are none.
public struct FileDiff: Codable, Sendable, Hashable {
    public let sessionId: String
    public let path: String
    public let base: ReviewBase
    public let hunks: [DiffHunk]
    public let binary: Bool
    public let tooLarge: Bool
    /// Why the diff is not shown ("sensitive file", "unknown file"), if it is not.
    public let refusal: String?
    /// What the host left out of a diff it does show, in a sentence for the reader; nil when
    /// nothing was left out (and from an older host).
    public let note: String?

    public init(
        sessionId: String, path: String, base: ReviewBase, hunks: [DiffHunk], binary: Bool = false,
        tooLarge: Bool = false, refusal: String? = nil, note: String? = nil
    ) {
        self.note = note
        self.sessionId = sessionId
        self.path = path
        self.base = base
        self.hunks = hunks
        self.binary = binary
        self.tooLarge = tooLarge
        self.refusal = refusal
    }
}

/// The answer to `readFile`: up to a chunk of a text file's lines, or why it is refused.
public struct FileChunk: Codable, Sendable, Hashable {
    public let sessionId: String
    public let path: String
    /// The 1-based number of `lines[0]`.
    public let startLine: Int
    public let lines: [String]
    /// The file's line count (0 when refused).
    public let totalLines: Int
    /// The file's size in bytes, also when refused for its size or type.
    public let byteSize: Int
    /// Why the file is not shown ("binary file", "too large", "sensitive file"), if it is not.
    public let refusal: String?

    public init(
        sessionId: String, path: String, startLine: Int, lines: [String], totalLines: Int, byteSize: Int,
        refusal: String? = nil
    ) {
        self.sessionId = sessionId
        self.path = path
        self.startLine = startLine
        self.lines = lines
        self.totalLines = totalLines
        self.byteSize = byteSize
        self.refusal = refusal
    }

    /// The last line of the file is in this chunk (or the file is refused).
    public var isLast: Bool { refusal != nil || startLine + lines.count > totalLines }
}

/// The review's limits, shared by host and client.
public enum ReviewLimits {
    /// Files listed per `changes` answer.
    public static let maxFiles = 500
    /// Bytes of `git diff` output served for one file.
    public static let maxDiffBytes = 512 * 1024
    /// Bytes of a file the viewer reads.
    public static let maxFileBytes = 1 << 20
    /// Lines per `fileChunk`.
    public static let chunkLines = 4_000
    /// Sanitized text per `fileChunk`, in UTF-8 bytes. Small on purpose: a chunk is one line
    /// on the link, and a line that has started cannot be overtaken by an approval.
    public static let chunkBytes = 32 * 1024
    /// Characters kept of one diff or file line.
    public static let maxLineCharacters = 2_000
    /// A path's UTF-8 bytes (`PATH_MAX`).
    public static let maxPathBytes = 1_024
    /// Encoded bytes of one review answer, under `LineCodec.maxLineBytes` with room to spare.
    public static let maxAnswerBytes = 900 * 1024
}

/// Diff and file lines made safe to draw: tabs become spaces to the next stop of four,
/// every other hidden scalar a visible token (`TextSanitizer.reveal`), cut to a limit.
public enum ReviewText {
    public static let tabWidth = 4

    public static func line(_ raw: some StringProtocol, maxCharacters: Int = ReviewLimits.maxLineCharacters) -> String {
        var expanded = ""
        var column = 0
        for character in raw {
            if character == "\t" {
                let spaces = tabWidth - column % tabWidth
                expanded += String(repeating: " ", count: spaces)
                column += spaces
            } else {
                expanded.append(character)
                column += 1
            }
        }
        return TextSanitizer.reveal(expanded, maxLength: maxCharacters).text
    }
}
