import Foundation
import MCProtocol
import Observation

/// The "Needs you" queue: every pending approval plus every session that needs the user
/// for another reason, in priority order, with the user's seen and dismissed marks.
///
/// Rebuilt by `AppModel` whenever its data or clock changes; views only read it.
@MainActor
@Observable
public final class AttentionQueue {
    /// An item younger than this when it first appears is news; older ones (a reconnect,
    /// a laptop waking) are listed but never announced.
    public nonisolated static let freshWindow: TimeInterval = 300
    public nonisolated static let defaultStuckMinutes = 10

    /// Every live item, dismissed ones left out, in priority order.
    public private(set) var items: [AttentionItem] = []
    /// The items other than approvals that the filter and search let through. Approvals
    /// are drawn by the inbox's decision cards (`AppModel.cards`).
    public private(set) var others: [AttentionItem] = []
    public var filter: AttentionFilter = .all {
        didSet { refilter() }
    }
    /// Pending approvals plus the other items not yet seen: the inbox badge.
    public private(set) var unseenCount = 0

    /// Called with the items that just appeared (fresh and unseen) and the ids that left.
    @ObservationIgnored public var onChange: @MainActor (_ arrived: [AttentionItem], _ departed: [String]) -> Void = { _, _ in }
    /// How long a working session may go quiet before it counts as stuck.
    @ObservationIgnored public var stuckAfter: @MainActor () -> TimeInterval = {
        TimeInterval(AttentionQueue.defaultStuckMinutes * 60)
    }
    @ObservationIgnored public var signals = AttentionSignals()
    @ObservationIgnored private(set) var marks = AttentionMarks()
    @ObservationIgnored private var store: (any AttentionMarksStoring)?
    @ObservationIgnored private var knownIds: Set<String> = []
    /// False until the first sessions arrive: what is already there at launch is listed,
    /// never announced.
    @ObservationIgnored private var hasBaseline = false
    @ObservationIgnored private var query = ""

    public init() {}

    /// Remembers marks in `store` from now on, starting from what it holds.
    public func use(store: any AttentionMarksStoring) {
        self.store = store
        marks = store.load()
    }

    /// Approvals are shown unless the filter is "Other". The decision keys act on a card
    /// only while it is shown.
    public var showsApprovals: Bool { filter.includes(.approval) }

    public var approvalCount: Int { items.count { $0.kind == .approval } }
    public var otherCount: Int { items.count - approvalCount }

    func count(for filter: AttentionFilter) -> Int {
        switch filter {
        case .all: items.count
        case .approvals: approvalCount
        case .other: otherCount
        }
    }

    // MARK: Rebuilding

    /// `viewing` is the session on screen: its items count as seen.
    func rebuild(_ input: AttentionDerivation.Input, query: String, viewing: String?) {
        let derived = AttentionDerivation.items(input)
        if let viewing {
            for item in derived where item.sessionId == viewing && item.isDismissible && !marks.isSeen(item.id) {
                marks = marks.markingSeen(item.id)
                store?.save(marks)
            }
        }
        let live = derived
            .filter { !marks.isDismissed($0.id) }
            .map { $0.isDismissible ? $0.seen(marks.isSeen($0.id)) : $0 }
        let isBaseline = !hasBaseline
        hasBaseline = hasBaseline || !input.sessions.isEmpty || !input.cards.isEmpty
        let arrived = isBaseline ? [] : live.filter { item in
            !knownIds.contains(item.id) && !item.isSeen && input.now.timeIntervalSince(item.raisedAt) <= Self.freshWindow
        }
        let liveIds = Set(derived.map(\.id))
        let departed = knownIds.subtracting(liveIds).sorted()
        knownIds = liveIds
        self.query = query
        if live != items { items = live }
        refilter()
        if !arrived.isEmpty || !departed.isEmpty {
            onChange(arrived, departed)
        }
    }

    private func refilter() {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = items.filter { item in
            item.kind != .approval && filter.includes(item.kind) && (needle.isEmpty || item.searchKey.contains(needle))
        }
        if shown != others { others = shown }
        let unseen = items.count { !$0.isSeen }
        if unseen != unseenCount { unseenCount = unseen }
    }

    // MARK: Marks

    /// Marks an item seen: it stays listed but leaves the badge.
    public func markSeen(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), item.isDismissible, !item.isSeen else { return }
        marks = marks.markingSeen(id)
        store?.save(marks)
        items = items.map { $0.id == id ? $0.seen(true) : $0 }
        refilter()
    }

    /// Removes an item until it happens again. Approvals cannot be dismissed.
    public func dismiss(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), item.isDismissible else { return }
        marks = marks.markingDismissed(id)
        store?.save(marks)
        items.removeAll { $0.id == id }
        refilter()
    }

    public func item(id: String) -> AttentionItem? {
        items.first { $0.id == id }
    }
}
