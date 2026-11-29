import Foundation

/// The ids of the messages this session sent, which the mapper asks about from its
/// `ourMessageIds` closure. The most recent `limit` are kept.
final class ClaudeSentMessages: @unchecked Sendable {
    static let limit = 1_024

    private let lock = NSLock()
    private var order: [UUID] = []
    private var ids: Set<UUID> = []

    /// False when the id was there already.
    @discardableResult
    func insert(_ id: UUID) -> Bool {
        lock.withLock {
            guard ids.insert(id).inserted else { return false }
            order.append(id)
            if order.count > Self.limit { ids.remove(order.removeFirst()) }
            return true
        }
    }

    func remove(_ id: UUID) {
        lock.withLock {
            guard ids.remove(id) != nil else { return }
            order.removeAll { $0 == id }
        }
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { ids.contains(id) }
    }
}
