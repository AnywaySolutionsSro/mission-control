import Foundation

/// Where Claude Code writes a session's transcript:
/// `~/.claude/projects/<project>/<session-id>.jsonl`, `<project>` being the real path of the
/// working directory with every character other than ASCII letters and digits replaced by
/// `-` (one per UTF-16 unit, as Claude Code's JavaScript does).
public enum ClaudeTranscriptPath {
    /// Claude Code shortens longer project names and appends a hash we do not reproduce;
    /// such sessions are found through the hook's `transcript_path` instead.
    static let maxProjectNameLength = 200
    static let maxPathBytes = Int(PATH_MAX) - 1

    /// `~/.claude/projects`, the only place Claude transcripts are read from.
    public static func allowedRoot(home: String) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".claude/projects")
    }

    /// The transcript of session `sessionId` started in `cwd`, or `nil` when the id is not
    /// a UUID or the project name would be shortened.
    public static func resolve(cwd: String, sessionId: String, home: String) -> URL? {
        guard UUID(uuidString: sessionId) != nil else { return nil }
        let real = TranscriptTailer.realPath(cwd) ?? cwd
        let name = String(decoding: real.utf16.map { unit in
            Self.isASCIIAlphanumeric(unit) ? unit : UInt16(UInt8(ascii: "-"))
        }, as: UTF16.self)
        guard name.utf16.count <= maxProjectNameLength else { return nil }
        return allowedRoot(home: home).appendingPathComponent(name).appendingPathComponent(sessionId + ".jsonl")
    }

    /// `path` when it is exactly `<root>/<project>/<uuid>.jsonl` (no `.`, `..`, empty
    /// components or NUL), else `nil`. Real paths are checked again when the file is read.
    public static func validate(_ path: String, root: URL) -> URL? {
        guard path.utf8.count <= maxPathBytes, !path.utf8.contains(0) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let rootParts = root.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == rootParts.count + 2, Array(parts.prefix(rootParts.count)) == rootParts else { return nil }
        let project = parts[rootParts.count]
        let file = parts[rootParts.count + 1]
        guard !project.isEmpty, project != ".", project != "..",
              file.hasSuffix(".jsonl"), UUID(uuidString: String(file.dropLast(".jsonl".count))) != nil
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func isASCIIAlphanumeric(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        default: false
        }
    }
}
