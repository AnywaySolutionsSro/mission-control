import Foundation

/// The offline cache on disk: one JSON file in a private (0700) directory under the user's
/// caches, written atomically with mode 0600 and file protection, never above `maxBytes`.
/// It holds decision details and conversation text, so it is bound to one Studio, read
/// only by this client, and removed when the Mac's role changes.
public struct OfflineCache: Sendable {
    public static let maxBytes = 20 * 1024 * 1024
    static let fileName = "offline-state.json"

    public let directory: URL
    public var file: URL { directory.appendingPathComponent(Self.fileName) }

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Caches/AI Mission Control/`.
    public static func standard(home: String = NSHomeDirectory()) -> OfflineCache {
        OfflineCache(directory: URL(fileURLWithPath: home).appendingPathComponent("Library/Caches/AI Mission Control"))
    }

    /// Writes `state`, shrunk to fit (see `encode`). A state that cannot fit removes the
    /// old file instead, so a stale cache never outlives a newer one that was too big.
    public func save(_ state: CachedState, limit: Int = maxBytes) throws {
        guard let data = Self.encode(state, limit: limit) else {
            clear()
            return
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// The cached state of `host`, or nil. A file that is too big, unreadable, of another
    /// format or another Studio is removed.
    public func load(host: String) -> CachedState? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int else { return nil }
        guard size <= Self.maxBytes,
              let data = try? Data(contentsOf: file),
              let state = try? Self.decoder.decode(CachedState.self, from: data),
              state.formatVersion == CachedState.formatVersion,
              state.host == host
        else {
            clear()
            return nil
        }
        return state
    }

    /// Removes the cache. Nothing to remove is fine.
    public func clear() {
        try? FileManager.default.removeItem(at: file)
    }

    /// `state` as JSON within `limit` bytes: whole timelines go first, least recently viewed
    /// first, then the resolved decisions. Nil when even sessions and pending do not fit.
    static func encode(_ state: CachedState, limit: Int = maxBytes) -> Data? {
        let fewerTimelines = (1...max(state.timelines.count, 1)).map { dropped in
            state.with(timelines: Array(state.timelines.dropLast(dropped)))
        }
        let candidates = [state] + fewerTimelines + [state.with(resolved: [], timelines: [])]
        let encoder = encoder
        // Lazily: each candidate is encoded only if the previous one did not fit.
        return candidates.lazy.compactMap { try? encoder.encode($0) }.first { $0.count <= limit }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Serializes the cache's file operations off the main actor.
public actor OfflineCacheStore {
    public nonisolated let cache: OfflineCache
    /// The last save's error, if it failed (shown nowhere; for logs and tests).
    public private(set) var lastError: (any Error)?

    public init(cache: OfflineCache) {
        self.cache = cache
    }

    public func save(_ state: CachedState) {
        do {
            try cache.save(state)
            lastError = nil
        } catch {
            lastError = error
        }
    }

    public func load(host: String) -> CachedState? {
        cache.load(host: host)
    }

    public func clear() {
        cache.clear()
    }
}
