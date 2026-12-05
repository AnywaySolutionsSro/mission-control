import Darwin
import Foundation

/// The file operations a journal needs. Injected, so a test can make a full disk.
public protocol JournalFiles: Sendable {
    /// Makes `directory` (mode 0700) when it is missing. Throws `.insecureDirectory` unless
    /// it then is a real directory of this user that nobody else can enter.
    func prepare(_ directory: URL) throws(JournalFailure)
    /// The names in `directory`.
    func list(_ directory: URL) throws(JournalFailure) -> [String]
    /// Makes `file` an empty regular file of this user, mode 0600, whether it existed or
    /// not. Never follows a link.
    func create(_ file: URL) throws(JournalFailure)
    /// Appends all of `data` to an existing file. A failure may leave part of it written.
    func append(_ data: Data, to file: URL) throws(JournalFailure)
    /// The first `limit` bytes of a regular file of this user. Never follows a link.
    func read(_ file: URL, limit: Int) throws(JournalFailure) -> Data
    func remove(_ file: URL) throws(JournalFailure)
}

/// The real file system.
///
/// An append is a `write` on a descriptor opened with `O_APPEND`, without `fsync`: the record
/// is in the kernel when `append` returns, so it survives the broker and the app. It does not
/// survive the machine losing power, which ends the agent as well.
public struct SystemJournalFiles: JournalFiles {
    public init() {}

    public func prepare(_ directory: URL) throws(JournalFailure) {
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw .io(errno: errno) }
        guard Self.isPrivateDirectory(directory.path) else { throw .insecureDirectory }
    }

    /// A directory (not a link to one) that this user owns and nobody else can enter.
    static func isPrivateDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
    }

    public func list(_ directory: URL) throws(JournalFailure) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            throw .io(errno: Self.failure(of: directory.path))
        }
        return names
    }

    /// Why a path that could not be listed is unusable.
    private static func failure(of path: String) -> Int32 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno }
        return EACCES
    }

    public func create(_ file: URL) throws(JournalFailure) {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .io(errno: errno) }
        defer { close(fd) }
        // The mode given to `open` only applies to a new file, and only under the umask.
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), fchmod(fd, 0o600) == 0 else {
            throw .io(errno: EFTYPE)
        }
    }

    public func append(_ data: Data, to file: URL) throws(JournalFailure) {
        let fd = open(file.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw .io(errno: errno) }
        defer { close(fd) }
        try Self.check(Self.writeAll(data) { write(fd, $0.baseAddress, $0.count) })
    }

    /// Throws `.io` for an `errno` other than 0.
    static func check(_ code: Int32) throws(JournalFailure) {
        guard code == 0 else { throw .io(errno: code) }
    }

    /// Calls `write` until all of `data` is written. Returns 0, or the `errno` that stopped it
    /// (`EIO` when a write made no progress).
    static func writeAll(_ data: Data, using write: (UnsafeRawBufferPointer) -> Int) -> Int32 {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(UnsafeRawBufferPointer(rebasing: buffer[offset...]))
                guard written >= 0 else {
                    if errno == EINTR { continue }
                    return errno
                }
                guard written > 0 else { return EIO }
                offset += written
            }
            return 0
        }
    }

    public func read(_ file: URL, limit: Int) throws(JournalFailure) -> Data {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw .io(errno: errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { throw .io(errno: EFTYPE) }
        return try Self.readAll(limit: limit) { Darwin.read(fd, $0.baseAddress, $0.count) }
    }

    /// Calls `read` until `limit` bytes are read or the file ends.
    static func readAll(limit: Int, using read: (UnsafeMutableRawBufferPointer) -> Int) throws(JournalFailure) -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: readChunk)
        while data.count < limit {
            let wanted = min(chunk.count, limit - data.count)
            let (count, code) = chunk.withUnsafeMutableBytes { buffer in
                let count = read(UnsafeMutableRawBufferPointer(rebasing: buffer[..<wanted]))
                return (count, errno)
            }
            guard count >= 0 else {
                if code == EINTR { continue }
                throw .io(errno: code)
            }
            guard count > 0 else { break }
            data.append(contentsOf: chunk[..<min(count, wanted)])
        }
        return data
    }

    private static let readChunk = 64 << 10

    public func remove(_ file: URL) throws(JournalFailure) {
        guard unlink(file.path) == 0 else { throw .io(errno: errno) }
    }
}

/// Which of a journal's files a record is in.
enum JournalStream: String, Sendable {
    /// Records a restore needs: `journal-<first seq>.jsonl`.
    case essential = "journal"
    /// Records the next complete message repeats (stream deltas): `stream-<first seq>.jsonl`.
    case ephemeral = "stream"
    /// A copy of the pinned handshake, records 1 to N: `pinned-<N>.jsonl`.
    case pinned
}

/// The name of one journal file: its stream and a sequence number, 19 digits.
struct JournalFileName: Equatable, Hashable, Sendable {
    /// No journal reaches this: a larger number in a name or a record is not ours.
    static let maxSeq: Int64 = 1 << 53
    private static let digits = 19
    private static let suffix = ".jsonl"

    let stream: JournalStream
    /// The first sequence number the file may hold; for `pinned`, the last.
    let seq: Int64

    init(stream: JournalStream, seq: Int64) {
        self.stream = stream
        self.seq = seq
    }

    /// Nil unless `name` is exactly what `name` of some value gives.
    init?(_ name: String) {
        let parts = name.dropLast(Self.suffix.count).split(separator: "-", omittingEmptySubsequences: false)
        guard name.hasSuffix(Self.suffix), parts.count == 2, let stream = JournalStream(rawValue: String(parts[0])),
              parts[1].utf8.count == Self.digits, parts[1].utf8.allSatisfy({ UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0 }),
              let seq = Int64(parts[1]), (1...Self.maxSeq).contains(seq)
        else { return nil }
        self.init(stream: stream, seq: seq)
    }

    var name: String {
        let number = String(seq)
        return stream.rawValue + "-" + String(repeating: "0", count: max(0, Self.digits - number.count)) + number + Self.suffix
    }

    /// The lowest sequence number a record in the file may have.
    var floor: Int64 {
        guard stream == .pinned else { return seq }
        return 1
    }

    /// The highest sequence number the name alone proves was given out: an empty segment
    /// named N says that N - 1 records came before it.
    var issued: Int64 {
        guard stream == .pinned else { return seq - 1 }
        return seq
    }
}

/// What a journal knows about one of its files without reading it again.
struct JournalSegment: Equatable, Sendable {
    let file: JournalFileName
    /// The sequence numbers in it, as runs.
    var runs: [ClosedRange<Int64>]
    /// The bytes of its complete entries.
    var bytes: Int

    /// The last sequence number in it; one below its name's when it is empty.
    var last: Int64 {
        guard let run = runs.last else { return file.seq - 1 }
        return run.upperBound
    }
}

/// Sets of sequence numbers as sorted runs.
enum SeqRanges {
    /// Adds `seq`, which is above everything in `runs`.
    static func append(_ seq: Int64, to runs: inout [ClosedRange<Int64>]) {
        guard let last = runs.last, last.upperBound + 1 == seq else {
            runs.append(seq...seq)
            return
        }
        runs[runs.count - 1] = last.lowerBound...seq
    }

    static func count(_ runs: [ClosedRange<Int64>]) -> Int {
        runs.reduce(0) { $0 + $1.count }
    }

    /// The union, sorted, with touching runs joined.
    static func merged(_ sets: [[ClosedRange<Int64>]]) -> [ClosedRange<Int64>] {
        var result: [ClosedRange<Int64>] = []
        for run in sets.joined().sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard let last = result.last, run.lowerBound <= last.upperBound + 1 else {
                result.append(run)
                continue
            }
            result[result.count - 1] = last.lowerBound...max(last.upperBound, run.upperBound)
        }
        return result
    }

    /// What is left of `runs` above `seq`.
    static func clipped(_ runs: [ClosedRange<Int64>], above seq: Int64) -> [ClosedRange<Int64>] {
        runs.compactMap { run in
            guard run.upperBound > seq else { return nil }
            return max(run.lowerBound, seq + 1)...run.upperBound
        }
    }

    /// The numbers in `from...through` that `present` (sorted) does not hold.
    static func gaps(present: [Int64], from: Int64, through: Int64) -> [ClosedRange<Int64>] {
        var gaps: [ClosedRange<Int64>] = []
        var expected = from
        for seq in present where seq >= expected {
            if seq > expected { gaps.append(expected...(seq - 1)) }
            expected = seq + 1
        }
        if expected <= through { gaps.append(expected...through) }
        return gaps
    }
}
