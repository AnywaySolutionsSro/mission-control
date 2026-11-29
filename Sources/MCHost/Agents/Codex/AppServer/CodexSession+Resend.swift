import Foundation
import MCProtocol

/// A `turn/start` or `turn/steer` an earlier host wrote for a message, and how it was answered.
struct CodexSentMessage: Sendable, Equatable {
    enum Outcome: Sendable, Equatable {
        case accepted
        /// app-server answered with an error. `noTurn`: a steer that found no turn to steer.
        case refused(code: Int, noTurn: Bool)
        /// No answer will be read: it timed out, or the session ended.
        case failed(AgentFailure)

        init(_ reply: RPCCorrelator.Reply) {
            switch reply {
            case .result: self = .accepted
            case .error(let code, let message):
                self = .refused(code: code, noTurn: code == CodexSession.noActiveTurnCode && message.contains(CodexSession.noActiveTurnText))
            case .failed(let failure): self = .failed(failure)
            }
        }
    }

    let requestId: Int64
    let isStart: Bool
    /// Nil while the journal holds no answer.
    var outcome: Outcome?
}

/// The messages an earlier host wrote, by the client's id for each: the most recent `limit`.
/// The last line written for a message stands: the start that followed its refused steer.
struct CodexSentMessages: Sendable {
    static let limit = 256

    private var byClient: [UUID: CodexSentMessage] = [:]
    private var byRequest: [Int64: UUID] = [:]
    private var order: [UUID] = []

    var count: Int { byClient.count }

    func message(_ clientId: UUID) -> CodexSentMessage? {
        byClient[clientId]
    }

    mutating func wrote(_ clientId: UUID, requestId: Int64, isStart: Bool) {
        if let earlier = byClient[clientId] {
            byRequest[earlier.requestId] = nil
        } else {
            order.append(clientId)
        }
        byClient[clientId] = CodexSentMessage(requestId: requestId, isStart: isStart, outcome: nil)
        byRequest[requestId] = clientId
        guard order.count > Self.limit else { return }
        let oldest = order.removeFirst()
        if let gone = byClient.removeValue(forKey: oldest) { byRequest[gone.requestId] = nil }
    }

    /// The request `requestId` was answered, when it is one of a message.
    mutating func answered(_ requestId: Int64, _ reply: RPCCorrelator.Reply) {
        guard let clientId = byRequest[requestId] else { return }
        byClient[clientId]?.outcome = CodexSentMessage.Outcome(reply)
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
    /// `timedOut`'s text for a request of an earlier host whose method is not kept.
    static let journaledRequest = "journaled request"

    /// What `send` does for a message an earlier host already wrote.
    enum Resend: Equatable {
        /// Nothing is known of it: it is written, under the client's id.
        case write
        /// The process took it: nothing is written.
        case done(SendReceipt)
        /// Its steer found no turn, and no start followed: the start is written, under its own id.
        case startAnew
    }

    /// Looks up a message by the client's id. One whose line has no answer yet waits for
    /// that answer, in the journal's stead. Throws what the answer was when the message was
    /// refused, timed out or was lost with the session.
    func resend(_ clientId: UUID) async throws(AgentFailure) -> Resend {
        guard let known = resent.message(clientId) else { return .write }
        let outcome: CodexSentMessage.Outcome
        if let read = known.outcome {
            outcome = read
        } else {
            outcome = CodexSentMessage.Outcome(await journaledAnswer(known.requestId))
            try requireRunning()
        }
        switch outcome {
        case .accepted: return .done(known.isStart ? .startedTurn : .injected)
        case .refused(_, noTurn: true) where !known.isStart: return .startAnew
        case .refused(let code, _): throw Self.refusal(code)
        case .failed(let failure): throw failure
        }
    }

    /// A message line of an earlier host, read from the journal.
    func wroteMessage(_ id: Int64, method: String, params: JSONValue) {
        guard let clientId = WireField.string(params, "clientUserMessageId").flatMap(UUID.init(uuidString:)) else { return }
        resent.wrote(clientId, requestId: id, isStart: method == Self.turnStartMethod)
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

    /// Waits for the answer to a request an earlier host wrote. One that is not waited for
    /// (it was forgotten to make room for newer ones) fails at once, as timed out.
    func journaledAnswer(_ id: Int64) async -> RPCCorrelator.Reply {
        guard journaled[id] != nil else { return .failed(.timedOut(Self.journaledRequest)) }
        return await withCheckedContinuation { journalWaiters[id, default: []].append($0) }
    }

    /// The request `id` of an earlier host has its answer, or will get none.
    func settled(journaled id: Int64, _ reply: RPCCorrelator.Reply) {
        resent.answered(id, reply)
        for waiter in journalWaiters.removeValue(forKey: id) ?? [] { waiter.resume(returning: reply) }
    }

    /// No answer to a request of an earlier host is waited for any more: each fails with
    /// `failure`, or with `timedOut(<its method>)`. For a line that was too long to keep
    /// (it may have been the answer), for `requestTimeout` after a restore, and for the end
    /// of the session. A `turn/start` among them no longer makes the next turn the user's.
    func expireJournaled(with failure: AgentFailure? = nil) {
        let waited = journaled
        journaled = [:]
        for (id, method) in waited {
            settled(journaled: id, .failed(failure ?? .timedOut(method.isEmpty ? Self.journaledRequest : method)))
        }
        if failure == nil, waited.values.contains(Self.turnStartMethod) { awaitingOwnTurn = false }
    }

    /// After a restore: the requests of an earlier host that are still unanswered get
    /// `requestTimeout` on the injected clock, from now.
    func armJournaledExpiry() {
        guard !journaled.isEmpty else { return }
        let deadline = clock().addingTimeInterval(Self.seconds(requestTimeout))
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
        guard clock() >= deadline else { return true }
        note("journaled requests timed out: \(journaled.count)")
        expireJournaled()
        return false
    }
}
