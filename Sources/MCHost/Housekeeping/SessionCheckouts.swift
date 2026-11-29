import Darwin
import Foundation

/// The checkouts where Octopod ran a session lately: one JSON file (mode 600) in the app's
/// data folder mapping a checkout's real path to when the engine last saw a session in it.
/// A project's build folders go by themselves only in such a checkout (or one the user
/// listed in Settings): a checkout that is only run, never worked on through Octopod,
/// keeps its `node_modules` until the user clicks.
///
/// A file that cannot be read (a link, someone else's, too large, not this JSON) reads as
/// empty, which holds build folders back; it is then written over only when it is a
/// regular file of the user's.
struct SessionCheckouts: Sendable {
    /// How long a session counts.
    static let window: TimeInterval = 90 * 86_400
    static let maxEntries = 512
    static let maxFileBytes = 1 << 20
    /// A checkout already seen this recently is not written again.
    static let refreshEvery: TimeInterval = 3_600

    let file: URL

    /// The checkouts seen within `window`, with when; invalid entries left out.
    func load(now: Date) -> [String: Date] {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return [:] }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let data = try? handle.read(upToCount: Self.maxFileBytes + 1), data.count <= Self.maxFileBytes,
              let stored = try? JSONDecoder().decode([String: Date].self, from: data)
        else { return [:] }
        return Self.kept(stored, now: now)
    }

    /// `known` with `checkouts` seen at `now`, and whether that is worth writing (a new
    /// checkout, or one last seen over `refreshEvery` ago).
    static func seen(_ checkouts: [String], in known: [String: Date], now: Date) -> (all: [String: Date], changed: Bool) {
        var all = known
        var changed = false
        for checkout in checkouts where HousekeepingRows.isRow(checkout) {
            if let last = all[checkout], now.timeIntervalSince(last) < refreshEvery { continue }
            all[checkout] = now
            changed = true
        }
        return (kept(all, now: now), changed)
    }

    func save(_ checkouts: [String: Date]) throws {
        try HostPaths.secureDirectory(file.deletingLastPathComponent().path)
        var info = stat()
        if lstat(file.path, &info) == 0, info.st_mode & S_IFMT != S_IFREG || info.st_uid != getuid() {
            throw HostPathsError.refusedFile(file.path)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(checkouts).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Full paths seen within `window` (and not in the future), the newest `maxEntries`.
    static func kept(_ checkouts: [String: Date], now: Date) -> [String: Date] {
        let fresh = checkouts.filter { path, at in
            HousekeepingRows.isRow(path) && (0...window).contains(now.timeIntervalSince(at))
        }
        let newest = fresh.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(maxEntries)
        return Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }
}
