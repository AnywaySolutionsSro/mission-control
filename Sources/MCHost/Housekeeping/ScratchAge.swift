import Darwin
import Foundation

/// How old a scratchpad is: a bounded walk of the whole folder for its newest change.
extension LeftoverScanner {
    static let maxAgeDepth = 16
    static let maxAgeEntries = 50_000
    static let unreadNote = "too large or unreadable to check for recent changes"

    /// One step of a walk through a folder, as `fts` gives it.
    enum Walked: Equatable {
        case entry(info: Int32, level: Int, device: dev_t, modified: Int)
        case end
        case failed

        /// What `fts_read` returning nothing means: the end when `errno` is still 0, else an error.
        init(endedWith code: Int32) {
            self = code == 0 ? .end : .failed
        }
    }

    /// How long nothing anywhere in the folder has changed: `now` less the newest
    /// modification time of the folder and everything in it, links not followed. Nil (to be
    /// read as "not quiet") when that cannot be known in full.
    static func age(
        of path: String, at now: Date, until deadline: Date = .distantFuture, maxDepth: Int = maxAgeDepth, maxEntries: Int = maxAgeEntries
    ) -> TimeInterval? {
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { free(paths[0]) }
        let stream = fts_open(&paths, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil)!
        defer { fts_close(stream) }
        let newest = newestChange(until: deadline, maxDepth: maxDepth, maxEntries: maxEntries) {
            errno = 0
            guard let entry = fts_read(stream) else { return Walked(endedWith: errno) }
            let status = entry.pointee.fts_statp.pointee
            return .entry(
                info: Int32(entry.pointee.fts_info), level: Int(entry.pointee.fts_level), device: status.st_dev,
                modified: status.st_mtimespec.tv_sec)
        }
        return newest.map { now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval($0))) }
    }

    /// The newest modification time (seconds) among everything `next` yields, or nil when
    /// the walk does not cover the folder in full: it failed or met something unreadable,
    /// went deeper than `maxDepth` or past `maxEntries`, ran past `deadline`, yielded
    /// nothing, or met an entry on another volume than the first (a volume mounted inside
    /// is not entered, so what it holds cannot be dated).
    static func newestChange(
        until deadline: Date, maxDepth: Int, maxEntries: Int, clock: () -> Date = Date.init, next: () -> Walked
    ) -> Int? {
        var newest: Int?
        var root: dev_t?
        var seen = 0
        var step = next()
        while case .entry(let info, let level, let device, let modified) = step {
            if seen % 256 == 0, clock() > deadline { return nil }
            seen += 1
            guard ![FTS_DNR, FTS_ERR, FTS_NS].contains(info), seen <= maxEntries, level <= maxDepth, device == root ?? device else {
                return nil
            }
            root = device
            newest = max(newest ?? .min, modified)
            step = next()
        }
        return step == .end ? newest : nil
    }
}
