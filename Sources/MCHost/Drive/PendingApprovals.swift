import Foundation
import MCProtocol

/// The requests the live agents wait on, by the decision each was shown as. Owned by
/// `HostEngine`; a value type, so every change is the engine's own.
///
/// It is what makes an answer go only to a request the live process sent, only to the
/// session that asked, and once: `take` removes the request, a cancelled one is gone, and
/// a decision this does not hold ("unknown decision") has nothing to answer.
public struct PendingApprovals: Sendable {
    private struct Key: Hashable {
        let sessionId: String
        let id: AgentRequestID
    }

    private struct Entry {
        let sessionId: String
        let request: ApprovalRequest
        /// The order requests arrived in, for `cancelAll`.
        let order: Int
    }

    private var entries: [UUID: Entry] = [:]
    private var decisions: [Key: UUID] = [:]
    private var arrivals = 0

    /// The most requests one session may have pending. An agent that asks more is not
    /// answered for the excess: nothing is kept, so nothing can allow it.
    public static let maxPerSession = 64
    /// The longest request id held, in UTF-8 bytes.
    public static let maxIdBytes = 128

    /// What `add` did with a request.
    public enum Added: Equatable, Sendable {
        /// Held as a new pending decision.
        case kept
        /// Held, and the earlier decision under the same request id was withdrawn: expire it.
        case replaced(UUID)
        /// Not held: the decision id already names another request.
        case alreadyHeld
        /// Not held: the session already has `maxPerSession` pending.
        case full
        /// Not held: the request id is empty or longer than `maxIdBytes`, or no session is named.
        case invalid
    }

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    /// Request `id` of `sessionId` is pending: the agent waits on it and the user decides.
    /// Nothing else may answer that id meanwhile.
    public func holds(_ id: AgentRequestID, sessionId: String) -> Bool {
        decisions[Key(sessionId: sessionId, id: id)] != nil
    }

    /// Remembers `request` of `sessionId` as pending decision `decision`. Only `.kept` and
    /// `.replaced` hold it; after any other result the request must not be shown as decidable.
    ///
    /// An agent that sends a request id again asks something else under it. The earlier
    /// decision is then withdrawn (`.replaced`), so the caller expires it: what the user read
    /// under it must never be answered into the new request. A decision id that is already
    /// held names its request for good (`.alreadyHeld`).
    @discardableResult
    public mutating func add(_ request: ApprovalRequest, decision: UUID, sessionId: String) -> Added {
        guard !sessionId.isEmpty, (1...Self.maxIdBytes).contains(request.id.raw.utf8.count) else { return .invalid }
        guard entries[decision] == nil else { return .alreadyHeld }
        let key = Key(sessionId: sessionId, id: request.id)
        let displaced = decisions[key]
        guard displaced != nil || entries.values.count(where: { $0.sessionId == sessionId }) < Self.maxPerSession else {
            return .full
        }
        if let displaced { entries[displaced] = nil }
        arrivals += 1
        entries[decision] = Entry(sessionId: sessionId, request: request, order: arrivals)
        decisions[key] = decision
        return displaced.map { .replaced($0) } ?? .kept
    }

    /// The request behind `decision`, removed: it is answered once. `nil` when it was
    /// answered, cancelled or never held.
    public mutating func take(decision: UUID) -> (sessionId: String, request: ApprovalRequest)? {
        guard let entry = entries.removeValue(forKey: decision) else { return nil }
        decisions[Key(sessionId: entry.sessionId, id: entry.request.id)] = nil
        return (entry.sessionId, entry.request)
    }

    /// The agent of `sessionId` withdrew request `id`: the decision to expire, if it was pending.
    public mutating func cancel(_ id: AgentRequestID, sessionId: String) -> UUID? {
        guard let decision = decisions.removeValue(forKey: Key(sessionId: sessionId, id: id)) else { return nil }
        entries[decision] = nil
        return decision
    }

    /// A turn or the process of `sessionId` ended: every decision to expire, oldest first.
    public mutating func cancelAll(sessionId: String) -> [UUID] {
        let gone = entries.filter { $0.value.sessionId == sessionId }.sorted { $0.value.order < $1.value.order }
        for (decision, entry) in gone {
            entries[decision] = nil
            decisions[Key(sessionId: sessionId, id: entry.request.id)] = nil
        }
        return gone.map(\.key)
    }

    /// The request of `decision` runs in `checkout` or below it: the first condition of an
    /// approve from the phone. The checkout is resolved first (`realpath`), so a checkout
    /// reached through a link is judged where it really is. The working directory is judged
    /// as the agent gave it: absolute, with no `..` (after a link that would lead elsewhere
    /// than its text says; a real working directory has none), and with no link on the way
    /// that leads out (`PathGuard`, which reads links without following them). An unknown
    /// decision, working directory or checkout is outside.
    public func cwdInside(decision: UUID, checkout: URL) -> Bool {
        guard let cwd = entries[decision]?.request.cwd, cwd.hasPrefix("/"),
              let root = Self.realPath(checkout.path(percentEncoded: false))
        else { return false }
        let parts = cwd.split(separator: "/")
        guard !parts.contains(".."), !parts.contains(".") else { return false }
        var path = "/" + parts.joined(separator: "/")
        // Named through the checkout's own, unresolved path: the same place under the real root.
        let given = "/" + checkout.path(percentEncoded: false).split(separator: "/").joined(separator: "/")
        if path == given || path.hasPrefix(given + "/") { path = root + path.dropFirst(given.count) }
        guard path == root || path.hasPrefix(root + "/") else { return false }
        return PathGuard.staysInside(root: root, relative: String(path.dropFirst(root.count)))
    }

    /// `path` with every link resolved, or `nil` when it does not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
