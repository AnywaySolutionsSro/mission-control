import Darwin
import Foundation

/// Where Codex writes a session's rollout: `~/.codex/sessions/<yyyy>/<mm>/<dd>/rollout-…jsonl`.
/// The file name carries a timestamp and the thread id, so it is not derived from the
/// session: the file of a thread is looked for by its id (`ColdHistory`), and accepted only
/// when it passes `validate`.
public enum CodexRolloutPath {
    static let maxPathBytes = Int(PATH_MAX) - 1
    /// Directories between the root and the file: Codex uses three (year, month, day).
    static let maxDirectoryDepth = 4
    static let filePrefix = "rollout-"
    static let fileSuffix = ".jsonl"

    /// `~/.codex/sessions`, the only place Codex rollouts are read from.
    public static func allowedRoot(home: String) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".codex/sessions")
    }

    /// `path` when it names an existing `rollout-*.jsonl` regular file owned by this user,
    /// lexically under `root` (no `.`, `..`, empty components or NUL, at most
    /// `maxDirectoryDepth` directories deep) and, with every symlink resolved, still under
    /// the root's real path. Else `nil`. The tailer checks the file again on every read.
    public static func validate(_ path: String, root: URL) -> URL? {
        guard path.utf8.count <= maxPathBytes, !path.utf8.contains(0) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let rootParts = root.path.split(separator: "/", omittingEmptySubsequences: false)
        let depth = parts.count - rootParts.count - 1
        guard (0...maxDirectoryDepth).contains(depth), Array(parts.prefix(rootParts.count)) == rootParts else { return nil }
        let rest = parts.dropFirst(rootParts.count)
        guard rest.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }), let file = rest.last,
              file.hasPrefix(filePrefix), file.hasSuffix(fileSuffix),
              file.count > filePrefix.count + fileSuffix.count
        else { return nil }
        guard isOwnedRegularFile(path, under: root.path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func isOwnedRegularFile(_ path: String, under root: String) -> Bool {
        guard let realRoot = TranscriptTailer.realPath(root),
              let real = TranscriptTailer.realPath(path), real.hasPrefix(realRoot + "/")
        else { return false }
        var info = stat()
        // lstat: the reported path itself must not be a symlink.
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }
}
