import Darwin
import Foundation

/// Follows one agent transcript (JSON lines, append-only) from a byte offset.
///
/// Each `poll` opens the file afresh, reads what was appended since the last poll and hands
/// out complete lines; an unterminated last line waits for its newline. The file may not
/// exist yet (Claude Code creates it after the first prompt). When it is replaced (another
/// inode) or truncated (shorter than the offset), reading restarts from 0 after `.reset`.
///
/// Security: the file must be a regular file owned by this user, opened without following
/// a symlink, inside a directory whose real path lies under `allowedRoot`. Anything else is
/// refused and nothing is read.
public struct TranscriptTailer: Sendable {
    public enum Event {
        /// Everything handed out so far is void: the file was replaced or truncated.
        case reset
        case line(Substring)
    }

    public enum Outcome: Equatable, Sendable {
        /// No file (yet), or its directory or the allowed root does not exist.
        case absent
        /// A symlink, not a regular file, not ours, or outside the allowed root.
        case refused
        /// Read to the end of the file, or `budget` bytes when `more` is true.
        case read(more: Bool)
    }

    /// Lines longer than this are skipped (Claude Code's reach about 2 MB).
    public static let defaultMaxLineBytes = 4 * 1_048_576
    /// Bytes read per poll at most, so one huge transcript cannot stall the others.
    public static let defaultReadBudget = 16 * 1_048_576
    static let chunkBytes = 65_536

    public let path: String
    public let allowedRoot: String
    let readBudget: Int
    private(set) var offset: off_t = 0
    private var identity: (device: dev_t, inode: ino_t)?
    private var lines: TranscriptLineBuffer
    /// Set only during `skipToEnd` and `skipToTail`: how many bytes before the end to keep.
    private var skipping: off_t?

    public init(
        path: String,
        allowedRoot: String,
        maxLineBytes: Int = TranscriptTailer.defaultMaxLineBytes,
        readBudget: Int = TranscriptTailer.defaultReadBudget
    ) {
        self.path = path
        self.allowedRoot = allowedRoot
        self.readBudget = readBudget
        lines = TranscriptLineBuffer(maxLineBytes: maxLineBytes)
    }

    /// Reads what was appended since the last poll, calling `handle` for a reset (always
    /// before any line) and for each complete line.
    public mutating func poll(_ handle: (Event) -> Void) -> Outcome {
        let name = (path as NSString).lastPathComponent
        guard let realRoot = Self.realPath(allowedRoot),
              let directory = Self.realPath((path as NSString).deletingLastPathComponent)
        else { return .absent }
        guard directory.hasPrefix(realRoot + "/") else { return .refused }
        // Opened through the checked real directory, refusing a symlink anywhere on the way,
        // so a directory swapped for a link after the check is not followed either.
        let fd = open(directory + "/" + name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ELOOP ? .refused : .absent }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            return .refused
        }
        let replaced = identity.map { $0.device != info.st_dev || $0.inode != info.st_ino } ?? false
        if replaced || info.st_size < offset {
            offset = 0
            lines.clear()
            handle(.reset)
        }
        identity = (info.st_dev, info.st_ino)
        if let keep = skipping {
            offset = max(0, info.st_size - keep)
            lines.clear()
            return .read(more: false)
        }
        return .read(more: read(fd, handle))
    }

    /// Moves past everything the file holds now, without reading it: later polls hand out
    /// only what is appended. A file that does not exist yet is read from its start.
    public mutating func skipToEnd() -> Outcome {
        skipToTail(keeping: 0)
    }

    /// Moves to `bytes` before the end of the file (its start when it is shorter): the next
    /// poll hands out only the file's tail, whose first line may start mid-line.
    public mutating func skipToTail(keeping bytes: Int) -> Outcome {
        skipping = off_t(max(0, bytes))
        defer { skipping = nil }
        return poll { _ in }
    }

    /// True when the budget ran out before the end of the file.
    private mutating func read(_ fd: Int32, _ handle: (Event) -> Void) -> Bool {
        var chunk = [UInt8](repeating: 0, count: Self.chunkBytes)
        var total = 0
        while total < readBudget {
            let count = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, min(Self.chunkBytes, readBudget - total), offset) }
            guard count > 0 else { return false }
            offset += off_t(count)
            total += count
            chunk.withUnsafeBufferPointer { buffer in
                lines.feed(UnsafeBufferPointer(rebasing: buffer[..<count])) { handle(.line($0)) }
            }
        }
        return true
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
