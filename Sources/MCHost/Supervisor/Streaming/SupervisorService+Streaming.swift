import Foundation
import MCProtocol

/// A thread's turn as the user sees it while it runs (assistant spec §8.6): the reply's text
/// as it is written (`threadDelta`), what the Supervisor does (`threadActivity`), Stop and
/// New conversation. Only a turn the user asked for streams, only to the thread's clients
/// that announced `ClientFeature.threadDeltas`; every other client gets the whole reply at
/// the end, as before. Nothing here spends: deltas come from requests the run pays for anyway.
extension SupervisorService {
    /// The ledger's error of a run the user stopped.
    static let stoppedByUser = "stopped by the user"

    /// Remembers the run that holds `path` (and the brain thread it answers in), for Stop.
    func holdThread(_ path: String, run: UUID, key: ThreadKey) {
        threadRuns[path] = (run, key)
    }

    /// Forgets the run's hold on its thread, its stop and its draft (`answered`: it stored
    /// a reply). True when the user had stopped it.
    @discardableResult
    func releaseThread(_ path: String, run: UUID, answered: Bool) -> Bool {
        if threadRuns[path]?.id == run { threadRuns[path] = nil }
        endDraft(path, run: run, answered: answered)
        return stoppedRuns.remove(run) != nil
    }

    /// The failure a run's requester is sent, if any. A client that reads deltas is told of
    /// a stopped run by the draft's end instead: its user pressed Stop and expects no error.
    static func reportable(_ failure: String?, stopped: Bool, to client: ClientOutbox?) -> String? {
        guard let failure, !(stopped && client?.features.contains(.threadDeltas) == true) else { return nil }
        return stopped ? stoppedByUser : failure
    }

    /// Begins `run`'s turn in `path` and returns its events (the check of a Stop that came
    /// before the turn began); nil when the user stopped the run
    /// before (it then never reaches the brain and spends nothing). Synchronous, so no Stop
    /// can fall between the check and the brain having the turn. A turn that streams opens
    /// the draft of its reply `replyId` first.
    func begin(_ turn: BrainTurn, run: UUID, in path: String, replyId: UUID) -> AsyncStream<BrainEvent>? {
        guard !stoppedRuns.contains(run) else { return nil }
        if turn.streams { beginDraft(path, messageId: replyId, run: run) }
        return brain.turn(turn)
    }

    /// Folds a turn's events into its answer, its progress feeding the draft.
    func fold(_ events: AsyncStream<BrainEvent>, run: UUID, in path: String) async -> Result<SupervisorAnswer, BrainFailure> {
        await BrainEvent.answer(of: events, onProgress: { await self.progress($0, in: path, run: run) })
    }

    // MARK: - Requests

    func handleStreaming(_ message: ClientMessage) async -> [ServerMessage] {
        switch message {
        case .stopSupervisorTurn(let thread):
            // No turn holds the thread (it ended while the link was down, or never began): the
            // asker is told at once, so its composer never waits for an end that will not come.
            guard threadRuns[thread] != nil else {
                userClaims &+= 1
                return [.threadActivity(thread: thread, messageId: UUID(), activity: .ended)]
            }
            await stopTurn(in: thread)
            return []
        case .newSupervisorConversation(let thread):
            return await newConversation(in: thread)
        default:
            return [.error("not a supervisor message")]
        }
    }

    /// Stops the user's turn that holds `path` (the reply to a typed message, or any panel
    /// run), once, through its brain thread or before its turn begins. Nothing else holds a
    /// thread: Stop never stops a summary, ideas, a briefing or a wake (a wake gives way only
    /// to a typed message, A14). The user comes first: a wake or briefing deciding now does
    /// not start after it (`userClaims`).
    func stopTurn(in path: String) async {
        userClaims &+= 1
        guard let run = threadRuns[path], stoppedRuns.insert(run.id).inserted else { return }
        await brain.cancel(thread: run.key)
    }

    /// Starts a new conversation in `path` (a listed project's thread, or the panel's) and
    /// sends the thread again to its clients. A wake of the project gives way; any other run
    /// there refuses it. With nothing said since the last start it does nothing.
    func newConversation(in path: String) async -> [ServerMessage] {
        userClaims &+= 1
        let isGlobal = path == Self.globalKey
        if !isGlobal {
            guard await project(path) != nil else { return [.error(HostErrorText.unknownProject)] }
            await yieldWake(path)
        }
        guard !busy.contains(path) else { return [.error("the supervisor is still answering")] }
        do {
            guard try ledger.startConversation(thread: path) else { return [] }
            if isGlobal {
                broadcast(.supervisorThread(try globalState()), to: path)
            } else if !pushState(path) {
                return [.error(HostErrorText.storeFailure)]
            }
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        return []
    }

    // MARK: - The draft

    /// Opens the draft of the reply `messageId` that `run` writes in `path`.
    func beginDraft(_ path: String, messageId: UUID, run: UUID) {
        drafts[path] = ThreadDraft(thread: path, messageId: messageId, run: run)
    }

    /// One step of the turn drafting in `path`. Text goes to each streaming client that has
    /// room, paced; an activity line goes after the text before it.
    func progress(_ event: BrainEvent, in path: String, run: UUID) {
        guard var draft = drafts[path], draft.run == run else { return }
        switch event {
        case .restart:
            draft.restart()
        case .textDelta(let text):
            draft.append(text)
            flush(&draft, force: false)
            drafts[path] = draft
            scheduleFlush(path)
        case .activity(let name, let state):
            flush(&draft, force: true)
            let activity = ThreadActivity.tool(
                name: SupervisorText.line(name, maxBytes: ThreadStreamWire.maxToolNameBytes), phase: Self.phase(state))
            for client in streamingClients(path) {
                client.send(.threadActivity(thread: path, messageId: draft.messageId, activity: activity))
            }
        default:
            break
        }
        drafts[path] = draft
    }

    /// Closes the draft `run` wrote in `path`. When the turn stored no reply, its clients are
    /// told to drop it.
    func endDraft(_ path: String, run: UUID, answered: Bool) {
        guard let draft = drafts[path], draft.run == run else { return }
        drafts[path] = nil
        draftFlushes.removeValue(forKey: path)?.cancel()
        guard !answered else { return }
        for client in streamingClients(path) {
            client.send(.threadActivity(thread: path, messageId: draft.messageId, activity: .ended))
        }
    }

    /// Sets the sleep a held-back flush waits with (tests: a virtual one).
    func useDraftSleep(_ sleep: @escaping @Sendable (TimeInterval) async -> Void) {
        draftSleep = sleep
    }

    /// Text the pace held back goes when the first client's pace runs out, without waiting
    /// for the model's next event; then the next. One flush waits per thread.
    /// A client without room is not waited for: while only such clients are owed text, the
    /// flush looks again after `DeltaPacer.slowest`, so it never spins. Closed clients go.
    private func scheduleFlush(_ path: String) {
        guard draftFlushes[path] == nil, let draft = drafts[path] else { return }
        dropClosed(path)
        let owed = streamingClients(path).compactMap { client in
            draft.due(for: client.id, backlog: client.backlog).map { (due: $0, room: client.room > 0) }
        }
        guard !owed.isEmpty else { return }
        let wait = owed.filter(\.room).map(\.due).min().map { max($0.timeIntervalSince(clock()), 0) } ?? DeltaPacer.slowest
        let (run, sleep) = (draft.run, draftSleep)
        draftFlushes[path] = Task {
            await sleep(wait)
            await self.flushDue(path, run: run)
        }
    }

    /// Forgets what a client that subscribes again was sent of `path`'s draft, so its next
    /// delta starts the draft afresh at offset 0.
    func resumeDraft(_ path: String, for client: UUID) {
        drafts[path]?.forget(client)
    }

    private func dropClosed(_ path: String) {
        for (id, client) in subscribers[path] ?? [:] where client.isClosed {
            subscribers[path]?[id] = nil
        }
    }

    /// The held-back flush of `run`'s draft in `path`.
    func flushDue(_ path: String, run: UUID) {
        guard var draft = drafts[path], draft.run == run else { return }
        draftFlushes[path] = nil
        flush(&draft, force: false)
        drafts[path] = draft
        scheduleFlush(path)
    }

    private func flush(_ draft: inout ThreadDraft, force: Bool) {
        let now = clock()
        // A client without room catches up with a later delta, or with the whole reply.
        for client in streamingClients(draft.thread) where client.room > 0 {
            if let delta = draft.delta(for: client.id, backlog: client.backlog, now: now, force: force) {
                client.send(delta)
            }
        }
    }

    /// The thread's clients that read deltas.
    private func streamingClients(_ path: String) -> [ClientOutbox] {
        (subscribers[path] ?? [:]).values.filter { $0.features.contains(.threadDeltas) }
    }

    private static func phase(_ state: ToolState) -> ThreadActivity.ToolPhase {
        switch state {
        case .running: .running
        case .finished: .finished
        case .refused: .refused
        }
    }
}
