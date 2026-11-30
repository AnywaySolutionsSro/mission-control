import Foundation
import MCCore
import MCProtocol

/// The event stream: subscriptions (a snapshot first), emitting and broadcasting.
extension HostEngine {
    /// A snapshot first, then live events. Every subscription starts from a snapshot, so
    /// `cursor` is not needed to catch up: nothing pending is lost and nothing resolved repeats.
    /// `remote` marks a client that reached the host through `mc-relay` (a laptop over ssh),
    /// as opposed to the Studio's own window.
    public func subscribe(from cursor: Int64?, remote: Bool = false) async -> AsyncStream<ServerMessage> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: ServerMessage.self, bufferingPolicy: .bufferingOldest(Self.subscriberBuffer))
        do {
            continuation.yield(try snapshot())
            // The limits are host state, not in the snapshot: a new subscriber gets them at once.
            if let usage {
                continuation.yield(.event(seq: lastSeq, .usage(usage)))
            }
            for message in lifecycleGreeting() { continuation.yield(message) }
            // Agents that run without the host: shown until each is ended (`HostEngine+Lingering`).
            if !lingering.shown.isEmpty { continuation.yield(.lingeringSessions(lingering.shown)) }
            if lingering.stuck { continuation.yield(.lingeringCheckFailed(true)) }
            let id = UUID()
            subscribers[id] = continuation
            if remote { remoteSubscribers.insert(id) }
            logClient(connected: true, remote: remote)
            continuation.onTermination = { _ in
                Task { await self.unsubscribe(id) }
            }
            // Nor is the supervisor's budget: Settings shows it without a project open.
            if let supervisor {
                continuation.yield(.supervisorBudget(await supervisor.budgetSnapshot()))
            }
        } catch {
            log("host: building a snapshot failed: \(error)")
            continuation.finish()
        }
        return stream
    }

    /// At most once a minute the snapshot is also stored, then old events are pruned, so
    /// the event log stays bounded and always starts from a usable snapshot.
    private func snapshot() throws -> ServerMessage {
        let pending = Array(try store.pendingDecisions().prefix(Self.maxSnapshotPending))
        // "Decided for you" shows no detail, so resolved records travel without it: their
        // details must never push pending ones over the line cap (which would shorten them).
        let resolved = try store.recentResolved(limit: Self.maxSnapshotResolved).map { $0.summarized() }
        let event = HostEvent.snapshot(sessions: try store.sessions().map(flagged), pending: pending, resolved: resolved)
        let now = clock()
        if let last = lastSnapshotAt, now.timeIntervalSince(last) < Self.snapshotInterval {
            return .event(seq: lastSeq, event)
        }
        lastSeq = try store.append(event)
        lastSnapshotAt = now
        try store.pruneEvents(keepLast: eventsKept)
        return .event(seq: lastSeq, event)
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
        logClient(connected: false, remote: remoteSubscribers.remove(id) != nil)
    }

    func emit(_ raw: HostEvent) throws {
        let event: HostEvent
        if case .sessionUpdated(let session) = raw {
            event = .sessionUpdated(flagged(session))
        } else {
            event = raw
        }
        lastSeq = try appendEvent(event)
        broadcast(.event(seq: lastSeq, event))
    }

    /// `session` as clients see it: with its background work and its restriction, which
    /// the engine keeps in memory beside the stored row.
    func flagged(_ session: SessionInfo) -> SessionInfo {
        session.with(backgroundTasks: backgroundTasks[session.id]).with(restriction: drive.restrictions[session.id])
    }

    func isKnown(_ sessionId: String) -> Bool {
        ((try? session(sessionId)) ?? nil) != nil
    }

    /// Sends `message` to every subscriber; one that has fallen too far behind is dropped.
    func broadcast(_ message: ServerMessage) {
        for (id, continuation) in subscribers {
            if case .enqueued = continuation.yield(message) { continue }
            subscribers[id] = nil
            remoteSubscribers.remove(id)
            continuation.finish()
        }
    }
}
