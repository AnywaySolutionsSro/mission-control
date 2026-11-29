import Foundation
import MCProtocol

/// Restoring a session whose app-server outlived the app (spec §6a.2, R22).
///
/// The session's broker journals every line of the process (`in`) and every line written to
/// it (`out`). A host that attaches later gets them as a `TransportReplay`, and the session
/// folds them in order instead of shaking hands:
/// - an `in` record goes the way a live line goes, with the record's own time;
/// - an `out` record is "this was already written": the id of a request of Octopod's is
///   never used again, the answer to it is read for what it says, and the answer to a
///   request of app-server's closes that request.
///
/// The handshake is read from the journal with the checks of a live one: the supported
/// version, the ChatGPT subscription, the thread and its sandbox. The folder is trusted
/// only when the launch spec says so and the journaled `config/read` reply records it in
/// the user's own layer (`CodexTrust.recordsTrust`), as at a live start.
///
/// A restore writes nothing while it folds, and stops nothing. Afterwards, over a live
/// process, `start()` may write these and nothing else:
/// - the "no" to a request that nobody was shown and that the journal holds no answer to:
///   app-server still waits on it (`settle`);
/// - the reads of a start the journal holds no answer to (`completeReads`), and the lists
///   the journal says have changed (`followWhatChanged`);
/// - what holds the process to the spec's policy: a `thread/queue/delete` for a message that
///   was queued under another one, and a `turn/interrupt` for a turn the session did not
///   start (`holdToPolicy`).
///
/// It never writes an allow, a message or a second handshake, and an `out` record never
/// opens anything. A request that is open at the end is shown as it was, and waits for
/// `answer`.
///
/// Every record is untrusted, the `out` ones too: the journal is a file. All of a replay's
/// events are queued at once, without waiting for the consumer: nothing reads them before
/// `start()` returns. What that holds is bounded by what the broker keeps of a journal.
extension CodexSession {
    /// `handshakeFailed`'s text for a replay that holds no accepted handshake up to the
    /// thread's reply.
    static let noHandshake = "journal has no handshake"
    /// `timedOut`'s text for a replay the transport did not hand over in time.
    static let replayStep = "replay"
    /// `launchFailed`'s text when the broker of the process could not be reached.
    static let brokerStep = "broker"
    /// `refused`'s text for a journaled thread in a sandbox no load of Octopod's asks for:
    /// its process is stopped, not let go of.
    static let sandboxNotLaunched = "sandbox not launched"
    /// An `AgentNotice.warning` code: lines of the process are gone for good, so what is
    /// shown is not all it wrote.
    static let incompleteHistoryWarning = "history-incomplete"
    /// Requests of an earlier host that may wait for their answer. Past it the oldest is forgotten.
    static let maxJournaledRequests = 256
    static let rateLimitsRead = "account/rateLimits/read"
    static let modelList = "model/list"
    static let modeList = "collaborationMode/list"
    /// The last read of a start: its answer ends the handshake.
    static let skillsList = "skills/list"
    static let optionalReads: Set = [rateLimitsRead, modelList, modeList, skillsList]
    /// The requests of a start. Any other request was sent by a session that had started.
    static let handshakeMethods: Set = optionalReads.union(threadLoadMethods).union(["initialize", "account/read", "config/read"])
    /// The requests that carry a message of the user's.
    static let messageMethods: Set = [turnStartMethod, steerMethod, queueAddMethod]
    static let turnStartedMethod = "turn/started"
    static let turnCompletedMethod = "turn/completed"
    /// Notifications and requests about an item: they come only while their turn runs.
    static let itemPrefix = "item/"

    /// What a journal that is being folded has said so far.
    struct Restoring: Sendable {
        /// A journal is being folded: nothing is written, and its records are the past.
        var folding = false
        /// When the record in hand was journaled, and its number.
        var time = Date(timeIntervalSince1970: 0)
        var seq: Int64 = 0
        /// The `initialize` reply named the supported version.
        var greeted = false
        /// The `account/read` reply named the subscription.
        var subscribed = false
        /// A `config/read` reply was read before the thread's. Only the first one counts.
        var configWasRead = false
        /// That reply records the folder as trusted in the user's own layer.
        var trustRecorded = false
        /// The results of the reads that follow the thread's load, by method.
        var reads: [String: JSONValue] = [:]
        var catalogSaid = false
        /// Why the journaled handshake is not accepted.
        var refusal: AgentFailure?
        /// Lines are missing since the last one that named a turn: the turn that runs may
        /// not be the one the mapper knows.
        var turnUnknown = false
        /// The highest id of a request of Octopod's in the journal.
        var highestId: Int64 = 0
        /// The last journaled `turn/start` carried a wider policy than this session's, and
        /// its turn is not known to be over.
        var turnIsWider = false
        /// The policy the journaled thread load asked for, when it can be read.
        var loadPolicy: AppliedPolicy?
        /// A gap was skipped, and nothing since has said whether the policy known before it
        /// still holds: neither a line of the same turn nor an accepted `turn/start`.
        var policyUnsettled = false
        /// The policy is not known because of a gap, and no line since has said it.
        var policyIsTheGaps = false
    }

    /// One thing a replay says, at its place in the journal.
    private enum Step {
        case record(JournalRecord), gap(ClosedRange<Int64>), drop(JournalDrop)

        /// Where it begins, and the last number it covers.
        var bounds: (first: Int64, last: Int64) {
            switch self {
            case .record(let record): (record.seq, record.seq)
            case .gap(let range): (range.lowerBound, range.upperBound)
            case .drop(let drop): (drop.seq, drop.seq)
            }
        }
    }

    /// Folds `replay` into a session that was never started, and ends it: for a journal read
    /// from disk, whose process nobody is attached to. The events say what the session was
    /// when the journal stopped. With an exit in the journal, `exited` is the last of them.
    /// Without one nothing was seen to end: the events end with `broker-lost` and without
    /// `exited`, and nothing is withdrawn. The transport is never touched: nothing is
    /// started, written or stopped.
    ///
    /// Throws `refused("already started")` for a session that was started or restored
    /// before, and changes nothing then. A launch spec no session can start from is refused
    /// as `start()` refuses it. Throws what `fold` throws after ending the session.
    func restore(from replay: TransportReplay) async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        try checkLaunch()
        defer { letGo(lost: true) }
        do {
            try fold(replay, live: false)
        } catch {
            note("restore failed: \(Self.code(of: error))")
            throw error
        }
    }

    /// The transport's replay, when it attached to a process that was already running; nil
    /// for a fresh launch. A `stop()` that came meanwhile stands: `notRunning`. A transport
    /// that is not a broker's has `requestTimeout` of real time to hand it over
    /// (`timedOut("replay")`).
    func journaledReplay() async throws(AgentFailure) -> TransportReplay? {
        guard let replaying = transport as? any ReplayingTransport else { return nil }
        guard let durable else {
            let outcome = await BoundedWork.run(within: requestTimeout) { await replaying.replay() }
            guard !isStopping else { throw .notRunning }
            guard case .finished(let replay) = outcome else { throw .timedOut(Self.replayStep) }
            return replay
        }
        // A broker's transport bounds its own attach (retries, a busy broker, the replay):
        // a shorter wait here would give up a session that is about to arrive.
        let replay = await durable.replay()
        guard !isStopping else { throw .notRunning }
        // No replay and a failure: the broker was never reached, so there is nobody to
        // shake hands with.
        if replay == nil, await durable.failure() != nil { throw .launchFailed(Self.brokerStep) }
        return replay
    }

    // MARK: The fold

    /// Folds `replay` into a session that is starting, without a suspension: no call and no
    /// live line comes between two records.
    ///
    /// - Records are folded in sequence order, each number once: a repeat is skipped.
    /// - A gap is what a checkpoint or the ring of streamed pieces dropped (`skipped`).
    /// - A dropped line is shown where it was, as a live one is (`oversizedLine`). The first
    ///   dropped line, or else an exit that lost lines, also raises `history-incomplete`.
    /// - An exit in the replay ends the session: `exited` is its last event.
    /// - Refusals the journal holds no answer to are kept in `owed`, for `settle`.
    ///
    /// Throws what stopped the session while folding (an API key), why the journaled
    /// handshake is not accepted, or `handshakeFailed("journal has no handshake")`. It
    /// stops nothing itself.
    ///
    /// `live`: a process is attached and will be read. A journal that ends inside the
    /// handshake then leaves `catalog` to `completeReads`; otherwise it is said at the end.
    func fold(_ replay: TransportReplay, live: Bool) throws(AgentFailure) {
        restoring = Restoring(folding: true)
        var folded: Int64 = 0
        var highest: Int64 = 0
        for step in Self.steps(of: replay) {
            highest = max(highest, step.bounds.last)
            switch step {
            case .record(let record) where record.seq > folded:
                folded = record.seq
                fold(record)
            case .record: count("replay-repeated")
            case .gap:
                // Whatever is missing, the handshake was over before a journal is cut.
                announceCatalog(through: folded)
                skipped()
            case .drop(let drop): dropped(bytes: drop.bytes)
            }
        }
        // With no answer to the last read, the handshake ends where the journal does. Over a
        // live process the reads that are still owed are read first (`completeReads`).
        if live, replay.exit == nil, !restoring.catalogSaid, !thread.isEmpty, failure == nil {
            pendingReads = restoring.reads
        } else {
            announceCatalog(through: folded)
        }
        // A gap nothing settled: a turn may have begun and ended among the missing lines.
        if restoring.policyUnsettled { forgetPolicy() }
        // The journal no longer says what Codex runs with: the host's own record does.
        if restoring.policyIsTheGaps { appliedPolicy = spec.lastAppliedPolicy?.applied }
        if restoring.turnIsWider { publish([.notice(.warning(Self.widerTurnWarning))]) }
        let state = restoring
        restoring = Restoring()
        // The policy the journal ends with is told once, and none it passed through.
        if !thread.isEmpty { publish([.policy(appliedPolicy.map(CodexPolicy.init))]) }
        foldedThrough = highest
        handledSeq = folded
        // A request an earlier host sent may be among what is gone. Each took a number of
        // the journal, so the ids go on above its highest number and above every id it names.
        correlator.reserve(through: max(highest, state.highestId))
        let lost = replay.exit?.lost ?? 0
        note("restored: records=\(replay.records.count) gaps=\(replay.gaps.count) drops=\(replay.drops.count) lost=\(lost)")
        let loaded = !thread.isEmpty && failure == nil && state.refusal == nil
        if loaded { phase = .running }
        if let exit = replay.exit { ended(exit) }
        if let failure { throw failure }
        if let refusal = state.refusal { throw refusal }
        guard loaded else { throw .handshakeFailed(Self.noHandshake) }
        // The journal ends at a session at rest: it may be cut up to here.
        if mayCheckpoint { rest = CodexRestPoint(seq: highest, emitted: emitted) }
    }

    /// After a fold, on a session that runs and is read: what is still owed is written, in
    /// the order the requests came.
    func settle() {
        let waiting = owed
        owed = []
        refuse(waiting)
    }

    /// Lines are missing here. Nothing is shown for them: what a checkpoint cut was a
    /// session at rest, and what the ring dropped the complete lines repeat. Which turn runs
    /// after them is settled by the next line that says (`reconcileTurn`). A `turn/start`
    /// whose turn had not begun is forgotten: the turn that begins after the gap may be
    ///
    /// Nothing else is forgotten here. A journal is not cut by a checkpoint while a
    /// `turn/start` waits for its answer or its turn, so a gap there is the ring's: the turn
    /// that begins is still the user's. A request whose answer the gap holds expires by
    /// itself (`armJournaledExpiry`).
    ///
    /// The policy Codex runs with may not be the one known before the gap: a `turn/start`
    /// among the missing lines may have changed it. It still holds when the same turn runs
    /// after the gap; otherwise it is unknown (`forgetPolicy`) until a line says it again.
    private func skipped() {
        count("replay-gap")
        restoring.turnUnknown = true
        restoring.policyUnsettled = true
    }

    /// What Codex runs with is not known any more, because of a gap.
    private func forgetPolicy() {
        appliedPolicy = nil
        restoring.policyIsTheGaps = true
    }

    /// Records, gaps and drops by where they begin. The transport hands each list over in
    /// order; sorting again costs little and makes the fold independent of that.
    private static func steps(of replay: TransportReplay) -> [Step] {
        let steps = replay.records.map(Step.record) + replay.gaps.map(Step.gap) + replay.drops.map(Step.drop)
        return steps.enumerated()
            .sorted { ($0.element.bounds.first, $0.offset) < ($1.element.bounds.first, $1.offset) }
            .map(\.element)
    }

    private func fold(_ record: JournalRecord) {
        restoring.time = record.at
        restoring.seq = record.seq
        switch record.direction {
        case .agentToHost:
            reconcileTurn(record.line, at: record.at)
            received(record.line, at: record.at)
        case .hostToAgent: wrote(record.line, writeId: record.id)
        }
        place(openRequestsAt: record.seq)
        // The turn a journaled `turn/start` carried a wider policy for is over.
        if currentTurnId == nil, !awaitingOwnTurn { restoring.turnIsWider = false }
    }

    /// A line an earlier host wrote to the process. It is read with the decoder of the
    /// process's own lines, so its ids are bounded and checked the same way.
    /// - A request: its id is taken, and its answer is expected. A `turn/start` means the
    ///   turn that begins next is the user's. Any request but the handshake's own was sent
    ///   by a session that had started: the catalog is said before it at the latest.
    /// - An answer to a request of app-server's: that request is closed, whatever the
    ///   answer said, and owes no refusal.
    /// - Anything else (`initialized`, a line that is not JSON-RPC) changes nothing. A line
    ///   that is none of Octopod's is counted for the log.
    private func wrote(_ line: Data, writeId: UUID?) {
        switch JSONRPCMessage.decode(line) {
        case .request(.number(let id), let method, let params)?:
            restoring.highestId = max(restoring.highestId, id)
            remember(id, method)
            noteExtra(id, method: method, params: params)
            if Self.messageMethods.contains(method) { wroteMessage(id, method: method, params: params, writeId: writeId) }
            if Self.threadLoadMethods.contains(method), thread.isEmpty { restoring.loadPolicy = Self.loadPolicy(params) }
            if method == Self.turnStartMethod {
                awaitingOwnTurn = true
                restoring.turnIsWider = isWider(params)
            }
            // The handshake ended before this request: it is not part of what is pinned.
            if !Self.handshakeMethods.contains(method) { announceCatalog(through: restoring.seq - 1) }
        case .result(let id, _)?, .error(let id?, _, _)?:
            closed(id)
        case .notification?:
            // `initialized`: nothing is kept of it.
            break
        default:
            count("replay-unread")
        }
    }

    /// Keeps the id of a request an earlier host wrote until its answer is read, in the
    /// journal or live. The method is kept only when the session reads its answer. At most
    /// `maxJournaledRequests` wait: past that the one with the lowest id is forgotten, and
    /// its answer is then counted as unexpected.
    private func remember(_ id: Int64, _ method: String) {
        if journaled[id] == nil, journaled.count >= Self.maxJournaledRequests, let oldest = journaled.keys.min() {
            journaled[oldest] = nil
            // What it would have meant is forgotten with it; its answer is then unexpected.
            if case .queueAdd(let key)? = journaledExtras.removeValue(forKey: oldest) { queueing.remove(key) }
        }
        let kept = Self.handshakeMethods.contains(method) || Self.messageMethods.contains(method) || method == Self.queueDeleteMethod
        journaled[id] = kept ? method : ""
    }

    /// An earlier host answered request `id` of app-server's: it is no longer open, and no
    /// refusal is owed for it. An id that is not open closes nothing: an `out` record can
    /// close a request and never opens or answers one.
    private func closed(_ id: JSONRPCID) {
        guard let key = CodexEventMapper.requestKey(id) else { return count("replay-unread") }
        owed.removeAll { $0.answeredId == id }
        _ = mapper.takeRequest(AgentRequestID(raw: key))
        shown[key] = nil
        closed.insert(key)
    }

    /// Refusals the fold may not write: the journal may hold them further on. At most
    /// `maxOwedRefusals` are kept: a request past that gets no answer from this host, and
    /// the user is told once. That a journal holds many of them says nothing about whether
    /// the process reads its input, so it never ends the session.
    func owe(_ replies: [JSONRPCMessage]) {
        let kept = replies.prefix(max(0, Self.maxOwedRefusals - owed.count))
        owed.append(contentsOf: kept)
        guard kept.count < replies.count else { return }
        count("refusal-not-owed")
        if !owedOverflowed { publish([.notice(.warning(Self.unanswerableRequestWarning))]) }
        owedOverflowed = true
    }

    // MARK: The journaled handshake

    /// The answer to a request an earlier host wrote. While a journal is folded, the
    /// answers of the handshake are read as a live start reads them, each once and in the
    /// order of a start. Outside a fold, and for every other method, nothing is done here.
    func journaledReply(_ method: String, _ reply: RPCCorrelator.Reply) {
        let state = restoring
        guard state.folding, state.refusal == nil else { return }
        guard case .result(let value) = reply else { return read(method, nil) }
        switch method {
        case "initialize" where !state.greeted:
            do {
                try Self.requireSupported(value)
                restoring.greeted = true
            } catch {
                restoring.refusal = error
            }
        case "account/read" where state.greeted && !state.subscribed:
            do {
                try requireSubscription(value)
                restoring.subscribed = true
            } catch {
                restoring.refusal = error
            }
        case "config/read" where thread.isEmpty && !state.configWasRead:
            restoring.configWasRead = true
            restoring.trustRecorded = CodexTrust.recordsTrust(cwd: cwd, configRead: value)
        case _ where Self.threadLoadMethods.contains(method) && thread.isEmpty && state.greeted && state.subscribed:
            restoring.refusal = loadJournaledThread(value, trustRecorded: state.trustRecorded)
        default:
            read(method, value)
        }
    }

    /// One of the reads that follow the thread's load, answered with `value` or refused.
    /// The first result of each is kept. The answer to the last one ends the handshake.
    private func read(_ method: String, _ value: JSONValue?) {
        guard Self.optionalReads.contains(method), !thread.isEmpty, !restoring.catalogSaid else { return }
        if restoring.reads[method] == nil { restoring.reads[method] = value }
        if method == Self.skillsList { announceCatalog(through: restoring.seq) }
    }

    /// The journaled reply to the thread's load, judged as a live one is: with the trust
    /// the spec and the journaled `config/read` both vouch for, and the mode of the spec.
    /// Returns why it is not accepted.
    private func loadJournaledThread(_ opened: JSONValue, trustRecorded: Bool) -> AgentFailure? {
        trusted = spec.folderTrusted && trustRecorded
        guard trusted || mode != .bypass else { return .refused(Self.untrustedFolder) }
        if !trusted, mode == .acceptEdits { mode = .rules }
        threadLoaded(opened)
        // A sandbox Octopod never asks for is not a thread to let run: see `mustStop`.
        let reported = opened["sandbox"]?["type"]
        guard thread.isEmpty, reported != nil, !Self.restorableSandboxes.contains(reported) else { return threadFailure }
        return .refused(Self.sandboxNotLaunched)
    }

    /// `catalog`, the limits and the warnings, once, from the reads the journal answered,
    /// at the time of the record in hand. Nothing before the thread is loaded. `seq` is the
    /// last record of the handshake: what a pin must keep.
    private func announceCatalog(through seq: Int64) {
        let state = restoring
        guard !state.catalogSaid, !thread.isEmpty else { return }
        restoring.catalogSaid = true
        pinSeq = seq
        announce(
            limits: state.reads[Self.rateLimitsRead], models: state.reads[Self.modelList], modes: state.reads[Self.modeList],
            skills: state.reads[Self.skillsList], at: state.time)
        note("ready: \(trusted ? "trusted" : "untrusted") folder")
    }

    // MARK: Turns across a gap

    /// After a gap the turn the mapper knows may have ended among the missing lines, and
    /// another may have begun there. The first line after the gap that names a turn of this
    /// session's thread settles it. Only a line about an item or a turn's end is taken:
    /// those come while their turn runs.
    /// - It names another turn than the one that runs: that one ended in the gap. It is
    ///   closed as interrupted, which fails its running tool calls and withdraws its requests.
    /// - No turn runs and the line is about an item: its turn runs. It is begun here. Nobody
    ///   knows who started it, so it counts as the agent's.
    ///
    /// A `turn/started` needs none of this: the mapper ends the turn before it by itself.
    private func reconcileTurn(_ line: Data, at time: Date) {
        guard restoring.turnUnknown, let named = Self.turnNamed(by: line, thread: mapper.threadId) else { return }
        restoring.turnUnknown = false
        // Another turn than the one known before the gap: its `turn/start` is among the
        // missing lines, and so is the policy it carried.
        if mapper.activeTurnId != named.turn, startingTurnId != named.turn { forgetPolicy() }
        restoring.policyUnsettled = false
        // The turn a `turn/start` was answered with is not the one that runs: it is over.
        if let started = startingTurnId, started != named.turn {
            startingTurnId = nil
            awaitingOwnTurn = false
        }
        if let running = mapper.activeTurnId, running != named.turn, !named.begins {
            count("replay-turn-closed")
            publish(mapper.map(Self.turnNote(Self.turnCompletedMethod, running, status: "interrupted"), at: time))
        }
        if mapper.activeTurnId == nil, named.aboutItem {
            count("replay-turn-adopted")
            publish(mapper.map(Self.turnNote(Self.turnStartedMethod, named.turn, status: "inProgress"), at: time))
        }
    }

    /// The turn a line of app-server names, when the line is about an item or about a turn
    /// beginning or ending, and names `thread`.
    private static func turnNamed(by line: Data, thread: String?) -> (turn: String, begins: Bool, aboutItem: Bool)? {
        let method: String
        let params: JSONValue
        switch JSONRPCMessage.decode(line) {
        case .notification(let name, let sent)?, .request(_, let name, let sent)?: (method, params) = (name, sent)
        default: return nil
        }
        let aboutItem = method.hasPrefix(itemPrefix)
        let aboutTurn = method == turnStartedMethod || method == turnCompletedMethod
        guard aboutItem || aboutTurn, let thread, WireField.id(params, "threadId") == thread,
              let turn = aboutItem ? WireField.id(params, "turnId") : WireField.id(params["turn"], "id"), CodexEventMapper.isItemId(turn)
        else { return nil }
        return (turn, method == turnStartedMethod, aboutItem)
    }

    /// A turn's beginning or end, as app-server says it: for the mapper only, never written.
    private static func turnNote(_ method: String, _ turn: String, status: String) -> JSONRPCMessage {
        .notification(method: method, params: .object(["turn": .object(["id": .string(turn), "status": .string(status)])]))
    }
}

extension JSONRPCMessage {
    /// The id of the request this message answers, when it is an answer.
    var answeredId: JSONRPCID? {
        switch self {
        case .result(let id, _): id
        case .error(let id, _, _): id
        case .request, .notification: nil
        }
    }
}
