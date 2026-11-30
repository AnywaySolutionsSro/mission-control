import Darwin
import Foundation

/// Asks git whether a checkout holds a file whose changes git was told not to look at:
/// one marked assume-unchanged or skip-worktree, whose edits show in no status.
///
/// It runs `git ls-files -v -z` and reads the listing as a stream, so a repository of any
/// size can be checked: one chunk (`chunkBytes`) is held at a time, and each is released
/// before the next is read. Each record is `<tag> <path>` ended by a NUL;
/// only the first byte of a record is looked at. `S` (skip-worktree) or any byte that is
/// not an upper-case letter (a lower-case tag is assume-unchanged) is a hit, and git is
/// killed at the first one.
///
/// The answer is "none" only when the listing ended, without a hit, and git exited with
/// status 0. A git that cannot be started, a read that fails, a timeout, a non-zero exit or
/// more output than `maxBytes` all read as "may hide changes".
struct HiddenChangeScan: Sendable {
    static let standardTimeout: TimeInterval = 60
    static let standardMaxBytes = 256 << 20
    static let chunkBytes = 64 << 10

    /// Walks NUL-terminated records that arrive in chunks.
    struct Records: Sendable {
        private var atStart = true

        /// Whether a record that starts in `chunk` (or goes on from the one before) has a tag that is a hit.
        mutating func hides(_ chunk: Data) -> Bool {
            var index = chunk.startIndex
            while index < chunk.endIndex {
                if atStart, chunk[index] == UInt8(ascii: "S") || !(UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(chunk[index]) {
                    return true
                }
                atStart = false
                // (The rest of the record is skipped unread.)
                guard let end = chunk[index...].firstIndex(of: 0) else { return false }
                index = end + 1
                atStart = true
            }
            return false
        }
    }

    var timeout = standardTimeout
    var maxBytes = standardMaxBytes
    var chunkBytes = Self.chunkBytes
    /// Reads the next chunk of the listing; empty or nil at its end (replaced in tests).
    var read: @Sendable (FileHandle, Int) throws -> Data? = { try $0.read(upToCount: $1) }

    /// True only when `executable` with `arguments` printed a listing with no hit and exited with 0.
    /// The scan runs on a thread of its own, never on Dispatch's shared pool.
    func showsNone(_ executable: URL, _ arguments: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: readsNone(executable, arguments))
            }
        }
    }

    /// Starts git as the leader of its own process group (`Spawn.process`), with this
    /// process's environment and folder, as `Process` did. Its stdin is closed and its stderr
    /// is read and dropped. Past the deadline, or at a hit, the group gets SIGKILL: the listing
    /// then ends, and the exit is not a clean one. The group is signalled only until git is
    /// seen to exit, and git is collected only after that (`GroupKiller`), so no signal can
    /// reach a process that reused its id.
    private func readsNone(_ executable: URL, _ arguments: [String]) -> Bool {
        let spec = TransportSpec(
            executable: executable, arguments: arguments, environment: ProcessInfo.processInfo.environment,
            workingDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        guard let child = try? Spawn.process(spec) else { return false }
        close(child.stdin)
        Self.dropAll(child.stderr)
        let group = GroupKiller(pid: child.pid)
        let deadline = DispatchWorkItem { group.kill(timedOut: true) }
        scanDeadlines.asyncAfter(deadline: .now() + timeout, execute: deadline)
        let isHit = hides(FileHandle(fileDescriptor: child.stdout, closeOnDealloc: true))
        if isHit { group.kill(timedOut: false) }
        let exited = Spawn.awaitExit(child.pid)
        deadline.cancel()
        group.finish(killing: exited)
        let status = Spawn.reap(child.pid)
        return !isHit && !group.timedOut && status == 0
    }

    /// Reads `output` until the listing ends, a hit, too much output or a failed read.
    private func hides(_ output: FileHandle) -> Bool {
        var records = Records()
        var total = 0
        var isHit = false
        var isOpen = true
        while isOpen, !isHit {
            // Each chunk is released before the next is read: without the pool every one
            // would stay alive until the whole listing had been read.
            autoreleasepool {
                do {
                    let chunk = try read(output, chunkBytes) ?? Data()
                    isOpen = !chunk.isEmpty
                    total += chunk.count
                    isHit = total > maxBytes || records.hides(chunk)
                } catch {
                    // (A listing that cannot be read to its end proves nothing.)
                    isHit = true
                }
            }
        }
        return isHit
    }

    /// Reads `descriptor` to its end on a thread of its own and drops what it reads, so git
    /// never blocks on a full stderr pipe. Then closes it.
    private static func dropAll(_ descriptor: Int32) {
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 4 << 10)
            while Spawn.retrying({ Darwin.read(descriptor, &buffer, buffer.count) }) > 0 {}
            close(descriptor)
        }
    }
}

/// Where a scan's deadline fires. A queue of its own is served by a thread of its own when
/// Dispatch's shared pool is busy, so a held pool never lets git run past it. Its work is a
/// signal under a lock, never a wait.
private let scanDeadlines = DispatchQueue(label: "octopod.hidden-change-scan.deadlines")
