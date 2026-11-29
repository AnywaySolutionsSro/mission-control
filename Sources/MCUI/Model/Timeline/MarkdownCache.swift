import CryptoKit
import Foundation
import Synchronization

/// Rendered Markdown and how much of it is settled: what a view needs to skip the blocks
/// that cannot have changed.
///
/// The blocks come in two arrays, closed then open. While a reply grows, its renderings
/// share the closed array, so nothing is copied for the blocks that did not change.
public struct MarkdownRendering: Sendable {
    /// The blocks more text cannot change.
    public let closed: [MarkdownBlock]
    /// The blocks after them.
    public let open: [MarkdownBlock]
    /// Two renderings with the same generation have the same closed blocks; nil when the
    /// rendering names none.
    public let generation: Int?

    /// Finished text: nothing is named closed.
    public init(blocks: [MarkdownBlock]) {
        self.init(closed: [], open: blocks, generation: nil)
    }

    public init(closed: [MarkdownBlock], open: [MarkdownBlock], generation: Int?) {
        self.closed = closed
        self.open = open
        self.generation = generation
    }

    init(_ markdown: StreamingMarkdown) {
        self.init(closed: markdown.closed, open: markdown.open, generation: markdown.generation)
    }

    public var closedCount: Int { closed.count }
    public var count: Int { closed.count + open.count }
    /// Every block in order, as a new array.
    public var blocks: [MarkdownBlock] { closed + open }

    /// The block at `index` (0 ..< `count`).
    public func block(at index: Int) -> MarkdownBlock {
        index < closed.count ? closed[index] : open[index - closed.count]
    }
}

/// Remembers rendered Markdown, so a conversation re-drawn on every update parses each
/// reply once, and a reply that grows parses only its open tail (spec §8a.2).
///
/// Two stores, both bounded:
/// - **Finished text**, by the SHA-256 of its source. Past `capacity` entries, or
///   `byteCapacity` bytes of source in all (the newest entry always stays), the least
///   recently used entry goes. A collision-resistant hash means two different sources never
///   share an entry. Rendering happens outside the lock.
/// - **Rows being drawn**, by row id (`rendering(for:row:)`): one `StreamingMarkdown` each,
///   for the `streamCapacity` rows used last. A row that grows is parsed from its last
///   closed block, under the lock. When a row leaves this store, its final blocks go into
///   the first one: the states in between never do, so one long reply cannot push the
///   finished ones out.
public final class MarkdownCache: Sendable {
    public typealias Renderer = @Sendable (String) -> [MarkdownBlock]

    public static let defaultCapacity = 256
    /// UTF-8 bytes of source the finished entries may add up to.
    public static let defaultByteCapacity = 4 << 20
    public static let defaultStreamCapacity = 8

    private struct Entry {
        let blocks: [MarkdownBlock]
        let bytes: Int
        var used: UInt64
    }

    private struct Stream {
        var markdown: StreamingMarkdown
        var used: UInt64
    }

    private struct Limits {
        let capacity: Int
        let byteCapacity: Int
        let streamCapacity: Int
    }

    private struct State {
        var entries: [SHA256.Digest: Entry] = [:]
        var bytes = 0
        var streams: [String: Stream] = [:]
        var clock: UInt64 = 0

        mutating func lookUp(_ key: SHA256.Digest) -> [MarkdownBlock]? {
            guard var entry = entries[key] else { return nil }
            clock += 1
            entry.used = clock
            entries[key] = entry
            return entry.blocks
        }

        mutating func insert(_ blocks: [MarkdownBlock], for source: String, key: SHA256.Digest, limits: Limits) {
            clock += 1
            let replaced = entries.updateValue(Entry(blocks: blocks, bytes: source.utf8.count, used: clock), forKey: key)
            bytes += source.utf8.count - (replaced?.bytes ?? 0)
            while entries.count > limits.capacity || (bytes > limits.byteCapacity && entries.count > 1),
                  let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
                bytes -= oldest.value.bytes
                entries.removeValue(forKey: oldest.key)
            }
        }

        /// The row's rendering of `source`, if the row is held.
        mutating func advance(_ id: String, to source: String) -> MarkdownRendering? {
            // Take the stored copy out so the blocks are changed in place.
            guard var stream = streams.removeValue(forKey: id) else { return nil }
            clock += 1
            stream.used = clock
            _ = stream.markdown.advance(to: source)
            streams[id] = stream
            return MarkdownRendering(stream.markdown)
        }

        /// Holds a row; the rows used longest ago go to the finished entries.
        mutating func hold(_ markdown: StreamingMarkdown, for id: String, limits: Limits) {
            clock += 1
            streams[id] = Stream(markdown: markdown, used: clock)
            while streams.count > limits.streamCapacity, let oldest = streams.min(by: { $0.value.used < $1.value.used }) {
                streams[oldest.key] = nil
                let source = oldest.value.markdown.source
                insert(oldest.value.markdown.blocks, for: source, key: MarkdownCache.key(source), limits: limits)
            }
        }
    }

    public let capacity: Int
    public let byteCapacity: Int
    public let streamCapacity: Int
    private let renderer: Renderer
    private let state = Mutex(State())

    public init(
        capacity: Int = MarkdownCache.defaultCapacity, byteCapacity: Int = MarkdownCache.defaultByteCapacity,
        streamCapacity: Int = MarkdownCache.defaultStreamCapacity, renderer: @escaping Renderer = MarkdownRenderer.render
    ) {
        self.capacity = max(1, capacity)
        self.byteCapacity = max(0, byteCapacity)
        self.streamCapacity = max(1, streamCapacity)
        self.renderer = renderer
    }

    private var limits: Limits {
        Limits(capacity: capacity, byteCapacity: byteCapacity, streamCapacity: streamCapacity)
    }

    private static func key(_ source: String) -> SHA256.Digest {
        SHA256.hash(data: Data(source.utf8))
    }

    /// Finished text: rendered once per content.
    public func blocks(for source: String) -> [MarkdownBlock] {
        let key = Self.key(source)
        if let cached = state.withLock({ $0.lookUp(key) }) { return cached }
        let blocks = renderer(source)
        state.withLock { $0.insert(blocks, for: source, key: key, limits: limits) }
        return blocks
    }

    /// A conversation row's text, which may still grow. The blocks are those of
    /// `MarkdownRenderer.render(source)`.
    /// - A row held is advanced: the same text costs a comparison, more text parses the
    ///   open tail, anything else parses again from the start.
    /// - A row not held is looked up as finished text; if that misses, it is parsed and
    ///   held (by the streaming renderer, not by `renderer`).
    public func rendering(for source: String, row id: String) -> MarkdownRendering {
        if let held = state.withLock({ $0.advance(id, to: source) }) { return held }
        let key = Self.key(source)
        if let cached = state.withLock({ $0.lookUp(key) }) { return MarkdownRendering(blocks: cached) }
        var markdown = StreamingMarkdown()
        _ = markdown.advance(to: source)
        state.withLock { $0.hold(markdown, for: id, limits: limits) }
        return MarkdownRendering(markdown)
    }

    /// Finished entries held now.
    public var count: Int {
        state.withLock { $0.entries.count }
    }

    /// UTF-8 bytes of source the finished entries stand for.
    public var bytes: Int {
        state.withLock { $0.bytes }
    }

    /// Rows held now.
    public var streamCount: Int {
        state.withLock { $0.streams.count }
    }
}
