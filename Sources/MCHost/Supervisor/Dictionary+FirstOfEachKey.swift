import Foundation

extension Dictionary {
    /// The pairs by key; a key that comes again keeps its first value. Store rows and board
    /// steps are unique by id, so a repeat is not expected: it is kept out rather than
    /// trapping, as `Dictionary(uniqueKeysWithValues:)` would.
    init(firstOfEachKey pairs: some Sequence<(Key, Value)>) {
        self.init(pairs, uniquingKeysWith: { first, _ in first })
    }

    /// A copy with `value` under `key`, in place of any value there.
    func withValue(_ value: Value, forKey key: Key) -> Self {
        var copy = self
        copy[key] = value
        return copy
    }
}
