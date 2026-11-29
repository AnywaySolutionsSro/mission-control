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

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    /// Remembers `request` of `sessionId` as pending decision `decision`.
    ///
    /// An agent that sends a request id again asks something else under it. The earlier
    /// decision is then withdrawn and returned, so the caller expires it: what the user read
    /// under it must never be answered into the new request. A decision id that is already
    /// held names its request for good; the new one is not kept (and so never answered).
    @discardableResult
    public mutating func add(_ request: ApprovalRequest, decision: UUID, sessionId: String) -> UUID? {
        guard entries[decision] == nil else { return nil }
        let key = Key(sessionId: sessionId, id: request.id)
        let displaced = decisions[key]
        if let displaced { entries[displaced] = nil }
        arrivals += 1
        entries[decision] = Entry(sessionId: sessionId, request: request, order: arrivals)
        decisions[key] = decision
        return displaced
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
    /// approve from the phone. Judged on the path as the agent gave it: it must be absolute,
    /// `..` is folded first, and no link on the way may lead out (`PathGuard`, which reads
    /// links without following them). An unknown decision or working directory is outside.
    public func cwdInside(decision: UUID, checkout: URL) -> Bool {
        guard let cwd = entries[decision]?.request.cwd, cwd.hasPrefix("/") else { return false }
        let path = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let root = checkout.standardizedFileURL.path
        guard path == root || path.hasPrefix(root + "/") else { return false }
        return PathGuard.staysInside(root: root, relative: String(path.dropFirst(root.count)))
    }
}
