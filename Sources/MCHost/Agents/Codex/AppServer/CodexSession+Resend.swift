import Foundation
import MCProtocol

/// A line that was written for a message (`turn/start`, `turn/steer` or `thread/queue/add`),
/// by this session or by an earlier host, and how it was answered.
struct CodexSentMessage: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case start
        /// A steer into `turn`.
        case steer(turn: String)
        case queue
    }

    enum Outcome: Sendable, Equatable {
        case accepted
        /// app-server answered with an error. `noTurn`: a steer that found no turn to steer.
        case refused(code: Int, noTurn: Bool)

        /// Nil for a reply that is no answer of app-server's (a timeout, the session's end):
        /// what became of the line is then not known.
        init?(_ reply: RPCCorrelator.Reply) {
            switch reply {
            case .result: self = .accepted
            case .error(let code, let message):
                self = .refused(code: code, noTurn: code == CodexSession.noActiveTurnCode && message.contains(CodexSession.noActiveTurnText))
            case .failed: return nil
            }
        }
    }

    /// The JSON-RPC id and the write id the line went out under: a retry repeats both.
    let requestId: Int64
    let kind: Kind
    let writeId: UUID
    /// The policy a `turn/start` carried; nil when it could not be read, and once a second
    /// line with another policy went out under the same ids: which one Codex took is not known.
    var policy: CodexSession.AppliedPolicy?
    /// Nil while no answer was read: the line is unanswered, or what became of it is unknown.
    var outcome: Outcome?
}

/// The lines written for messages, by the client's id for each: the most recent `limit`.
/// The last line written for a message stands: the start that followed its refused steer.
struct CodexSentMessages: Sendable {
    static let limit = 256

    private var byClient: [UUID: CodexSentMessage] = [:]
    private var byRequest: [Int64: UUID] = [:]
    private var order: [UUID] = []
    /// The line a message had before its last one, while that last one may still be forgotten.
    private var replaced: [UUID: CodexSentMessage] = [:]

    var count: Int { byClient.count }

    func message(_ clientId: UUID) -> CodexSentMessage? {
        byClient[clientId]
    }

    func message(request requestId: Int64) -> CodexSentMessage? {
        byRequest[requestId].flatMap { byClient[$0] }
    }

    mutating func wrote(_ clientId: UUID, _ message: CodexSentMessage) {
        if let earlier = byClient[clientId] {
            byRequest[earlier.requestId] = nil
            replaced[clientId] = earlier
        } else {
            order.append(clientId)
        }
        byClient[clientId] = message
        byRequest[message.requestId] = clientId
        guard order.count > Self.limit else { return }
        let oldest = order.removeFirst()
        replaced[oldest] = nil
        if let gone = byClient.removeValue(forKey: oldest) { byRequest[gone.requestId] = nil }
    }

    /// The same line went out again under the ids it had, with `policy`. When that is
    /// another policy than the first line's, which one Codex took is not known.
    mutating func retried(_ requestId: Int64, policy: CodexSession.AppliedPolicy?) {
        guard let clientId = byRequest[requestId], byClient[clientId]?.policy != policy else { return }
        byClient[clientId]?.policy = nil
    }

    /// The request `requestId` was answered, when it is one of a message. A reply that is
    /// no answer of app-server's leaves the message as it was.
    mutating func answered(_ requestId: Int64, _ reply: RPCCorrelator.Reply) {
        guard let clientId = byRequest[requestId], let outcome = CodexSentMessage.Outcome(reply) else { return }
        byClient[clientId]?.outcome = outcome
    }

    /// A line that reached nothing. The line the message had before it stands again (the
    /// steer that found no turn, before a start that could not be written); without one the
    /// message was never written.
    mutating func forget(_ requestId: Int64) {
        guard let clientId = byRequest.removeValue(forKey: requestId) else { return }
        guard let earlier = replaced.removeValue(forKey: clientId) else {
            byClient[clientId] = nil
            order.removeAll { $0 == clientId }
            return
        }
        byClient[clientId] = earlier
        byRequest[earlier.requestId] = clientId
    }
}

/// A message that is sent again, and the requests an earlier host wrote (spec §6a.2).
///
/// A client may send a message twice: it did not hear that the first one arrived, or the
/// app restarted in between. The fold remembers the `turn/start` and `turn/steer` lines of
/// the journal by the client's id, with the JSON-RPC id of each and its answer. `send`
/// looks there first, so a message the process already has is never written again.
extension CodexSession {
    /// An `AgentNotice.warning` code: a turn an earlier host started runs with a wider
    /// policy than this session's launch spec allows now.
    static let widerTurnWarning = "codex-turn-policy-wider"
    static let steerMethod = "turn/steer"
    static let turnStartMethod = "turn/start"
    static let queueDeleteMethod = "thread/queue/delete"
    /// `timedOut`'s text for a request of an earlier host whose method is not kept.
    static let journaledRequest = "journaled request"

    /// What `send` does for a message that was written before.
    enum Resend: Equatable {
        /// Nothing is known of it: it is written, under the client's id.
        case write
        /// The process took it: nothing is written.
        case done(SendReceipt)
        /// Its steer found no turn, and no start followed: the start is written, under its own id.
        case startAnew
        /// What became of its line is not known (no answer was read in time): the same line
        /// is written again, under the same JSON-RPC id and the same write id. If the first
        /// one reached the process the broker drops this one, so nothing is doubled.
        case retry(CodexSentMessage)
    }

    /// Looks up a message by the client's id. One whose line an earlier host wrote and that
    /// has no answer yet waits for that answer. Throws what the answer was when the message
    /// was refused, and why no answer came when the wait ends without one.
    func resend(_ clientId: UUID) async throws(AgentFailure) -> Resend {
        guard var known = resent.message(clientId) else { return .write }
        if known.outcome == nil, journaled[known.requestId] != nil {
            let reply = await journaledAnswer(known.requestId)
            try requireRunning()
            if case .failed(let failure) = reply { throw failure }
            known.outcome = CodexSentMessage.Outcome(reply)
        }
        switch known.outcome {
        case .accepted?: return .done(Self.receipt(of: known.kind))
        case .refused(_, noTurn: true)? where known.kind != .start && known.kind != .queue: return .startAnew
        case .refused(let code, _)?: throw Self.refusal(code)
        case nil: return .retry(known)
        }
    }

    static func receipt(of kind: CodexSentMessage.Kind) -> SendReceipt {
        switch kind {
        case .start: .startedTurn
        case .steer: .injected
        case .queue: .queued
        }
    }

    /// The message a request of Octopod's carries, when it is one: who sent it, and the line
    /// as `resent` keeps it. `writeId` is the id the line goes out under.
    static func sentMessage(_ method: CodexMethod, requestId: Int64, writeId: UUID) -> (client: UUID, message: CodexSentMessage)? {
        let named: (client: String?, kind: CodexSentMessage.Kind, policy: AppliedPolicy?)
        switch method {
        case .turnStart(let turn):
            named = (turn.clientId, .start, AppliedPolicy(approval: turn.approvalPolicy, sandbox: turn.sandbox, collaboration: turn.mode))
        case .turnSteer(_, let turn, _, let clientId): named = (clientId, .steer(turn: turn), nil)
        case .queueAdd(_, let clientId, _): named = (clientId, .queue, nil)
        default: return nil
        }
        guard let client = named.client.flatMap(UUID.init(uuidString:)) else { return nil }
        return (client, CodexSentMessage(requestId: requestId, kind: named.kind, writeId: writeId, policy: named.policy, outcome: nil))
    }

    /// The answer to a request, for the message it may carry: what became of the message is
    /// known, and an accepted `turn/start` is the policy Codex runs with now. `method` is
    /// nil for an answer whose request is no longer waited for.
    /// - The policy is the one the line carried. It is nil (not known) when the line could
    ///   not be read, when another policy went out under the same ids, and when the session
    ///   holds no line for the request.
    func messageAnswered(_ id: Int64, method: String?, _ reply: RPCCorrelator.Reply) {
        resent.answered(id, reply)
        guard case .result = reply else { return }
        let message = resent.message(request: id)
        guard method == Self.turnStartMethod || message?.kind == .start else { return }
        appliedPolicy = message?.policy
    }

    /// A message line of an earlier host, read from the journal: `writeId` is the id its
    /// record has.
    func wroteMessage(_ id: Int64, method: String, params: JSONValue, writeId: UUID?) {
        guard let client = WireField.string(params, "clientUserMessageId").flatMap(UUID.init(uuidString:)) else { return }
        let kind: CodexSentMessage.Kind
        switch method {
        case Self.turnStartMethod: kind = .start
        case Self.queueAddMethod: kind = .queue
        default:
            guard let turn = WireField.id(params, "expectedTurnId") else { return }
            kind = .steer(turn: turn)
        }
        let policy = kind == .start ? Self.turnPolicy(params) : nil
        resent.wrote(client, CodexSentMessage(requestId: id, kind: kind, writeId: writeId ?? client, policy: policy, outcome: nil))
    }

    /// True when the policy a journaled `turn/start` carried is wider than what this
    /// session would send now: a sandbox that is not read-only where this one is, or an
    /// approval policy that asks less.
    func isWider(_ params: JSONValue) -> Bool {
        let ours = CodexLaunch.policy(mode: mode, folderTrusted: trusted)
        let sandbox = params["sandboxPolicy"]?["type"]
        let approval = params["approvalPolicy"]
        let readOnly = CodexSandboxPolicy.readOnly(network: false).json["type"]
        return (sandbox != ours.sandbox.json["type"] && sandbox != readOnly)
            || (approval != ours.approval.json && approval != CodexApprovalPolicy.onRequest.json)
    }

    // MARK: Requests of an earlier host

    /// Waits for the answer to a request an earlier host wrote, which must be one that is
    /// waited for (`journaled`).
    func journaledAnswer(_ id: Int64) async -> RPCCorrelator.Reply {
        await withCheckedContinuation { journalWaiters[id, default: []].append($0) }
    }

    /// The request `id` of an earlier host has its answer, or will get none.
    func settled(journaled id: Int64, method: String, _ reply: RPCCorrelator.Reply) {
        messageAnswered(id, method: method, reply)
        folded(extra: journaledExtras.removeValue(forKey: id), reply)
        for waiter in journalWaiters.removeValue(forKey: id) ?? [] { waiter.resume(returning: reply) }
    }

    /// No answer to a request of an earlier host is waited for any more: each fails with
    /// `failure`, or with `timedOut(<its method>)`. For a line that was too long to keep
    /// (it may have been the answer), for `requestTimeout` after a restore, and for the end
    /// of the session. A `turn/start` among them no longer makes the next turn the user's.
    /// What became of a message among them is then unknown: sent again, it is retried under
    /// the ids it had (`Resend.retry`).
    func expireJournaled(with failure: AgentFailure? = nil) {
        let waited = journaled
        journaled = [:]
        for (id, method) in waited {
            settled(journaled: id, method: method, .failed(failure ?? .timedOut(method.isEmpty ? Self.journaledRequest : method)))
        }
        if failure == nil, waited.values.contains(Self.turnStartMethod) { awaitingOwnTurn = false }
    }

    /// After a restore: the requests of an earlier host that are still unanswered get
    /// `requestTimeout` of awake time (`awake`), from now.
    func armJournaledExpiry() {
        guard !journaled.isEmpty else { return }
        let deadline = awake.now().addingTimeInterval(Self.seconds(requestTimeout))
        Task { [tick] in
            while self.awaitsJournaled(until: deadline) {
                try? await Task.sleep(for: tick)
            }
        }
    }

    /// False once nothing of an earlier host is waited for. Past `deadline`, what still is
    /// waited for expires.
    private func awaitsJournaled(until deadline: Date) -> Bool {
        guard !journaled.isEmpty, phase == .running else { return false }
        guard awake.now() >= deadline else { return true }
        note("journaled requests timed out: \(journaled.count)")
        expireJournaled()
        return false
    }

    // MARK: The policy and the queue across a restore

    /// What a request of an earlier host means to the session once it is answered, beyond
    /// its answer itself.
    enum JournaledExtra: Sendable, Equatable {
        /// A `thread/queue/add` for the message with this client id.
        case queueAdd(String)
        /// A `thread/queue/delete` of this entry.
        case queueDelete(String)
    }

    /// Notes what a journaled request will mean when its answer is read.
    func noteExtra(_ id: Int64, method: String, params: JSONValue) {
        switch method {
        case Self.queueAddMethod:
            guard let key = WireField.string(params, "clientUserMessageId")?.lowercased(), UUID(uuidString: key) != nil else { return }
            journaledExtras[id] = .queueAdd(key)
            queueing.insert(key)
        case Self.queueDeleteMethod:
            guard let entry = WireField.id(params, "queuedSubmissionId") else { return }
            journaledExtras[id] = .queueDelete(entry)
        default: break
        }
    }

    /// The answer to a journaled request, for what the session keeps beyond it:
    /// - an accepted `thread/queue/add` is a message that waits in the thread's queue;
    /// - a `thread/queue/delete` that deleted takes that message out again (`dropped`).
    private func folded(extra: JournaledExtra?, _ reply: RPCCorrelator.Reply) {
        switch (extra, reply) {
        case (.queueAdd(let key)?, .result(let added)):
            queueAnswered(added)
            queueing.remove(key)
        case (.queueAdd(let key)?, _): queueing.remove(key)
        case (.queueDelete(let entry)?, .result(let deleted)) where WireField.bool(deleted, "deleted") == true:
            guard let owner = queued.first(where: { $0.value.id == entry }) else { return }
            queued[owner.key] = nil
            publish([.inputState(clientId: owner.value.client, .dropped)])
        default: break
        }
    }

    /// The policy a `thread/start` or `thread/resume` line names: Codex starts the thread in
    /// its default collaboration mode. Nil when the line names another one than Octopod sends.
    static func loadPolicy(_ params: JSONValue) -> AppliedPolicy? {
        guard let approval = WireField.string(params, "approvalPolicy").flatMap(CodexApprovalPolicy.init(rawValue:)),
              let mode = WireField.string(params, "sandbox").flatMap(CodexSandboxMode.init(rawValue:))
        else { return nil }
        let sandbox: CodexSandboxPolicy = mode == .readOnly ? .readOnly(network: false) : .workspaceWrite(network: false)
        return AppliedPolicy(approval: approval, sandbox: sandbox, collaboration: .standard)
    }

    /// The policy a `turn/start` line names. Nil when any part of it is not one Octopod sends.
    static func turnPolicy(_ params: JSONValue) -> AppliedPolicy? {
        let sandbox = params["sandboxPolicy"]
        let policies: [CodexSandboxPolicy] = [.readOnly(network: false), .readOnly(network: true), .workspaceWrite(network: false), .workspaceWrite(network: true)]
        let modes: [CodexCollaboration] = [.standard, .plan]
        guard let approval = WireField.string(params, "approvalPolicy").flatMap(CodexApprovalPolicy.init(rawValue:)),
              let named = policies.first(where: { $0.json == sandbox }),
              let mode = modes.first(where: { $0.mode == WireField.string(params["collaborationMode"], "mode") })
        else { return nil }
        return AppliedPolicy(approval: approval, sandbox: named, collaboration: mode)
    }

    /// After a restore, over a live process: when the policy Codex runs with is not the
    /// spec's (or is not known), what waits in the queue is taken back, and a running turn
    /// the session did not start is interrupted, as after a mode change.
    func holdToPolicy() async {
        guard appliedPolicy != currentPolicy else { return }
        if !queued.isEmpty { await takeBackQueue() }
        if let turn = mapper.activeTurnId { stopIfUnderOldPolicy(turn) }
    }
}
