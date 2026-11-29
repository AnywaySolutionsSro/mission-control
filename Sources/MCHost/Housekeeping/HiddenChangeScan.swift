import Darwin
import Foundation

/// Asks git whether a checkout holds a file whose changes git was told not to look at:
/// one marked assume-unchanged or skip-worktree, whose edits show in no status.
///
/// It runs `git ls-files -v -z` and reads the listing as a stream, keeping none of it, so a
/// repository of any size can be checked. Each record is `<tag> <path>` ended by a NUL;
/// only the first byte of a record is looked at. `S` (skip-worktree) or any byte that is
/// not an upper-case letter (a lower-case tag is assume-unchanged) is a hit, and git is
/// killed at the first one.
///
/// The answer is "none" only when the listing ended, without a hit, and git exited with
/// status 0. A git that cannot be started, a timeout, a non-zero exit or more output than
/// `maxBytes` all read as "may hide changes".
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

    /// True only when `executable` with `arguments` printed a listing with no hit and exited with 0.
    func showsNone(_ executable: URL, _ arguments: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: readsNone(executable, arguments))
            }
        }
    }

    private func readsNone(_ executable: URL, _ arguments: [String]) -> Bool {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        guard (try? process.run()) != nil else { return false }
        // Past the deadline git is killed: the listing then ends, and its exit is not a clean one.
        let deadline = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        var records = Records()
        var total = 0
        var isHit = false
        while !isHit, let chunk = try? output.fileHandleForReading.read(upToCount: chunkBytes), !chunk.isEmpty {
            total += chunk.count
            isHit = total > maxBytes || records.hides(chunk)
        }
        if isHit { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        return !isHit && process.terminationReason == .exit && process.terminationStatus == 0
    }
}
