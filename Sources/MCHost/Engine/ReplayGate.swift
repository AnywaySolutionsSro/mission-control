import Foundation
import MCProtocol

/// Which sessions' events are a replay: what a restored driver re-tells from its broker's
/// journal (spec §6a.2). Owned by `HostEngine`; a value type, so every change is the engine's own.
///
/// While a session is gated its events rebuild the timeline and the session's state and
/// re-bind its approvals to their stored decisions, and cause nothing else: no push, no
/// notification, no new decision and no answer. A restore queues all of its events before
/// `start()` returns; the engine then knows how many the driver had emitted
/// (`EventCounting`); the last of them says the replay is over, and the gate stays shut
/// while the engine settles the restore, until `end`. Events the driver emitted live in
/// that moment are counted with the replay: the gate errs towards quiet, never towards a
/// second push or a second answer.
struct ReplayGate {
    /// Gated sessions, by how many of their events are still a replay. Nil: no count yet,
    /// every event is a replay. 0: the replay is over and the restore is being settled.
    private var remaining: [String: Int?] = [:]

    /// The session's events are a replay from now on, until `expect` or `end` says otherwise.
    mutating func begin(_ sessionId: String) {
        remaining[sessionId] = .some(nil)
    }

    /// The next `events` events of a gated session are its replay. True when there are
    /// none: the replay is over, and the caller settles the restore now, then calls `end`.
    mutating func expect(_ sessionId: String, events: Int) -> Bool {
        guard remaining[sessionId] != nil else { return false }
        remaining[sessionId] = .some(max(events, 0))
        return events <= 0
    }

    /// One event of the session was handled. True when it was the last of its replay: the
    /// caller settles the restore now, then calls `end`. The gate stays shut until then.
    mutating func handled(_ sessionId: String) -> Bool {
        guard case .some(.some(let left)) = remaining[sessionId], left > 0 else { return false }
        remaining[sessionId] = .some(left - 1)
        return left == 1
    }

    /// The session's events are live again (or it is gone).
    mutating func end(_ sessionId: String) {
        remaining[sessionId] = nil
    }

    /// True while the session's events are a replay.
    func suppressesSideEffects(_ sessionId: String) -> Bool {
        remaining[sessionId] != nil
    }

    var isEmpty: Bool { remaining.isEmpty }
}

/// A driver that counts the events it emitted, from its first on. After a restore the
/// count is how many events its replay queued (and any it emitted live since).
protocol EventCounting: AgentSession {
    var emittedEvents: Int { get async }
}

extension ClaudeSession: EventCounting {
    var emittedEvents: Int { emitted }
}

extension CodexSession: EventCounting {
    var emittedEvents: Int { emitted }
}

/// A driver that pins its handshake in the journal: records up to `handshakeEnd` are the
/// handshake, kept for good; what follows is the conversation the replay shows.
protocol HandshakePinning: AgentSession {
    var handshakeEnd: Int64 { get async }
}

extension ClaudeSession: HandshakePinning {
    var handshakeEnd: Int64 { pinSeq }
}

extension CodexSession: HandshakePinning {
    var handshakeEnd: Int64 { pinSeq }
}

/// A restored session's history from the agent's own files, and when its replay begins.
struct HeldHistory {
    let items: [TimelineItem]
    let replayFrom: Date?
}

extension HostEngine {
    /// When the conversation a restore's replay shows begins: the time of the first record
    /// after the pinned handshake. Nil when the replay holds nothing past the handshake, or
    /// the driver or transport cannot say. Only a fallback (`historyBefore`): clocks differ.
    func replayStart(of driver: any AgentSession, transport: (any AgentTransport)?) async -> Date? {
        guard let pinning = driver as? any HandshakePinning, let replaying = transport as? any ReplayingTransport,
              let replay = await replaying.replay()
        else { return nil }
        let end = await pinning.handshakeEnd
        return replay.records.first { $0.seq > end }?.at
    }

    /// Reads an attached session's history and holds it until its replay is in the timeline:
    /// what the replay shows is known only then (`mergeHistory`). Nothing for a session whose
    /// conversation is new, or whose timeline this run already filled.
    func holdHistory(
        of session: SessionInfo, from driver: any AgentSession, conversation: AgentLaunchSpec.Conversation,
        transport: (any AgentTransport)?
    ) async {
        guard !conversation.isNew, !drive.seeded.contains(session.id), timeline != nil else { return }
        do throws(AgentFailure) {
            let items = try await driver.history()
            drive.attachHistory[session.id] = HeldHistory(items: items, replayFrom: await replayStart(of: driver, transport: transport))
            drive.replayedIds[session.id] = []
        } catch {
            log("host: no history for session \(session.id) (\(error.logWord))")
        }
    }

    /// The replay is in the timeline: the held history goes before it, cut where the replay
    /// begins, so nothing shows twice and nothing is lost (`historyBefore`).
    func mergeHistory(of sessionId: String) async {
        let replayed = drive.replayedIds.removeValue(forKey: sessionId) ?? []
        guard let held = drive.attachHistory.removeValue(forKey: sessionId), let timeline,
              let session = try? session(sessionId)
        else { return }
        let earlier = Self.historyBefore(replayed: replayed, history: held.items, replayFrom: held.replayFrom)
        let shown = await timeline.items(of: session)
        drive.seeded.insert(sessionId)
        await timeline.seed(sessionId: sessionId, history: earlier + shown)
    }

    /// The part of `history` the replay does not show. By ids first: history up to the first
    /// item the replay shows too (the drivers name items the same way in both). Only when no
    /// id matches is the replay's first record's time the cut; with no replay at all, or no
    /// time to cut at, the whole history is kept: nothing is lost.
    static func historyBefore(replayed: Set<String>, history: [TimelineItem], replayFrom: Date?) -> [TimelineItem] {
        if let cut = history.firstIndex(where: { replayed.contains($0.id) }) { return Array(history[..<cut]) }
        guard !replayed.isEmpty, let replayFrom else { return history }
        return history.filter { $0.at < replayFrom }
    }
}
