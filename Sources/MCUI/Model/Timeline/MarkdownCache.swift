import CryptoKit
import Foundation
import Synchronization

/// Remembers rendered Markdown by the SHA-256 of its source, so a conversation re-drawn
/// on every update parses each reply once. Bounded: past `capacity` entries the least
/// recently used one goes. A collision-resistant hash means two different sources never
/// share an entry. Rendering happens outside the lock.
public final class MarkdownCache: Sendable {
    public typealias Renderer = @Sendable (String) -> [MarkdownBlock]

    public static let defaultCapacity = 256

    private struct Entry {
        let blocks: [MarkdownBlock]
        var used: UInt64
    }

    private struct State {
        var entries: [SHA256.Digest: Entry] = [:]
        var clock: UInt64 = 0

        mutating func lookUp(_ key: SHA256.Digest) -> [MarkdownBlock]? {
            guard var entry = entries[key] else { return nil }
            clock += 1
            entry.used = clock
            entries[key] = entry
            return entry.blocks
        }

        mutating func insert(_ blocks: [MarkdownBlock], for key: SHA256.Digest, capacity: Int) {
            clock += 1
            entries[key] = Entry(blocks: blocks, used: clock)
            if entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
    }

    public let capacity: Int
    private let renderer: Renderer
    private let state = Mutex(State())

    public init(capacity: Int = MarkdownCache.defaultCapacity, renderer: @escaping Renderer = MarkdownRenderer.render) {
        self.capacity = max(1, capacity)
        self.renderer = renderer
    }

    public func blocks(for source: String) -> [MarkdownBlock] {
        let key = SHA256.hash(data: Data(source.utf8))
        if let cached = state.withLock({ $0.lookUp(key) }) { return cached }
        let blocks = renderer(source)
        state.withLock { $0.insert(blocks, for: key, capacity: capacity) }
        return blocks
    }

    /// Entries held now.
    public var count: Int {
        state.withLock { $0.entries.count }
    }
}
