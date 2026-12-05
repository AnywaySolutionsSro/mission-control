import Foundation

/// Keys in the order they were last used, least recent first, with O(1) touch, removal and
/// eviction: a doubly linked list kept in a dictionary.
struct LRUOrder<Key: Hashable> {
    private struct Link {
        var previous: Key?
        var next: Key?
    }

    private var links: [Key: Link] = [:]
    private(set) var oldest: Key?
    private var newest: Key?

    var count: Int { links.count }

    /// `key` becomes the most recently used.
    mutating func touch(_ key: Key) {
        remove(key)
        links[key] = Link(previous: newest, next: nil)
        if let newest { links[newest]?.next = key }
        newest = key
        if oldest == nil { oldest = key }
    }

    mutating func remove(_ key: Key) {
        guard let link = links.removeValue(forKey: key) else { return }
        if let previous = link.previous { links[previous]?.next = link.next } else { oldest = link.next }
        if let next = link.next { links[next]?.previous = link.previous } else { newest = link.previous }
    }

    /// Removes and returns the least recently used key.
    mutating func removeOldest() -> Key? {
        guard let key = oldest else { return nil }
        remove(key)
        return key
    }
}
