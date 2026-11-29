import CoreGraphics

/// Remembers what a row measured, so a finished row is measured once per width (spec
/// §8a.2). An entry answers for one id at one width and one revision of the row's content:
/// a new width or a new revision measures again and replaces it.
///
/// Bounded: past `capacity` ids, the id measured longest ago goes.
struct RowHeightCache {
    static let defaultCapacity = 512

    private struct Entry {
        let width: CGFloat
        let revision: Int
        let size: CGSize
        var used: Int
    }

    let capacity: Int
    private var entries: [String: Entry] = [:]
    private var clock = 0
    /// How often `measure` ran.
    private(set) var measurements = 0

    init(capacity: Int = RowHeightCache.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// Ids held now.
    var count: Int { entries.count }

    /// The row's height at `width`, measured only when the cache has no answer.
    mutating func height(for id: String, width: CGFloat, revision: Int, measure: () -> CGFloat) -> CGFloat {
        size(for: id, width: width, revision: revision) { CGSize(width: width, height: measure()) }.height
    }

    /// The row's size when offered `width`, measured only when the cache has no answer.
    mutating func size(for id: String, width: CGFloat, revision: Int, measure: () -> CGSize) -> CGSize {
        clock += 1
        if var entry = entries[id], entry.width == width, entry.revision == revision {
            entry.used = clock
            entries[id] = entry
            return entry.size
        }
        measurements += 1
        let size = measure()
        entries[id] = Entry(width: width, revision: revision, size: size, used: clock)
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
            entries[oldest.key] = nil
        }
        return size
    }

    /// Forgets every measurement (the count of measurements stays).
    mutating func removeAll() {
        entries = [:]
    }
}
