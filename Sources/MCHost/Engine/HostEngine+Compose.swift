import Foundation
import MCProtocol

/// The composer: messages to a session's agent, taking one back, and interrupting a turn
/// (spec §6.4, §8 Composer).
///
/// - A message reaches the agent only through its driver (`AgentSession.send`). A session
///   without a live agent gets one first: its own conversation is resumed (`ensureRunning`).
/// - Every message with a `clientId` is answered with its `inputState`: one refused before it
///   reached an agent is answered `dropped`, then with the error that says why. A send that
///   may have landed is the one exception (below).
/// - A repeated `clientId` is acknowledged and not sent again (`RecentInputs`, and after a
///   restart of the host the store's `sent_inputs`, `Store+Inputs`). The repeating
///   connection is bound to the message too: a send still under way answers it as well (a
///   repeat with no connection waits for that answer, or until its caller is cancelled), and
///   so does the agent's later word.
/// - What the agent later says about a message (`AgentEvent.inputState`) goes to the
///   open connections that sent or repeated it, and to no other.
/// - A write that timed out, or under a broker one whose link went away, may still have
///   landed: it is answered "may not have been sent", never "dropped", so nothing invites a
///   blind resend. Its stored row stays unknown across restarts until a journal replay shows
///   the agent took it (`settleReplayed`).
extension HostEngine {
    static let emptyMessageReason = "empty message"
    static let mayNotHaveBeenSent = "The message may not have been sent. Check the conversation before sending it again."
    static let tooManyMentions = "too many mentions"
    static let invalidMention = "invalid mention"
    /// The driver's refusal of a typed slash command that only the palette runs, and what
    /// the user is told instead of "the agent refused".
    static let palettePrefix = "Use the command palette for /"
    static let maxMentions = 64
    static let maxMentionNameBytes = 256
    static let maxMentionPathBytes = 4_096

    /// One message from a client (`ClientMessage.sendText`).
    struct Outgoing {
        let sessionId: String
        let text: String
        let clientId: UUID?
        let mentions: [Mention]?
        let queue: Bool?
        /// From a laptop, the proof text that needs one carries (`textPresenceRefusal`).
        var proof: PresenceProof?
    }

    func sendText(_ message: Outgoing, client: ClientOutbox?) async -> [ServerMessage] {
        let text = Self.normalizeLineBreaks(message.text)
        guard text.utf8.count <= Self.maxTextBytes else { return refusing(message, "text too long") }
        guard !Self.hasControlCharacters(text) else { return refusing(message, "invalid characters") }
        let mentions: [Mention]
        switch checkedMentions(message.mentions, sessionId: message.sessionId) {
        case .success(let checked): mentions = checked
        case .failure(let refusal): return refusing(message, refusal.message)
        }
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !blank || !mentions.isEmpty else { return refusing(message, Self.emptyMessageReason) }
        // A resend after a reconnect, or a second press: acknowledged, never sent twice,
        // whatever became of the session since.
        if let clientId = message.clientId,
           let repeated = compose.inputs.repeatAnswer(clientId, sessionId: message.sessionId, client: client) {
            // Without a connection to answer later, the repeat waits for the first send's answer.
            guard repeated == .underWay, client == nil else { return answer(repeated, to: message, clientId: clientId) }
            return await awaitFirstAnswer(clientId)
        }
        // One this run never saw may have been handed to the agent before the host restarted.
        if let clientId = message.clientId, let earlier = storedRepeat(clientId, sessionId: message.sessionId) {
            return answer(earlier, to: message, clientId: clientId)
        }
        let found: SessionInfo?
        do {
            found = try session(message.sessionId)
        } catch {
            return refusing(message, HostErrorText.storeFailure)
        }
        guard let session = found else { return refusing(message, HostErrorText.unknownSession) }
        if let reason = Self.driveRefusal(for: session) { return refusing(message, reason) }
        if let held = conflictRefusal(session.id) { return refusing(message, held) }
        // A mention outside the checkout or of a secret, or a command that writes the agent's
        // configuration: from a laptop, only with a proof for this exact text (SEC2).
        if let refusal = textPresenceRefusal(message.text, proof: message.proof, session: session, client: client) {
            return refusing(message, [refusal])
        }
        let input = AgentInput(
            clientId: message.clientId ?? UUID(), text: text, mentions: mentions, queueForNextTurn: message.queue ?? false)
        compose.inputs.track(input.clientId, sessionId: session.id, client: client)
        let replies = await deliver(input, to: session, answering: message.clientId != nil)
        forwardToRepeaters(input.clientId, replies, sentBy: client)
        return replies
    }

    /// A message that never reached an agent: with a `clientId`, it is answered `dropped`
    /// first, so the client's chip never waits for a word that will not come.
    /// A message held back by an old terminal (I7): answered `dropped` first, then the hold.
    private func refusing(_ message: Outgoing, _ held: [ServerMessage]) -> [ServerMessage] {
        dropped(message) + held
    }

    private func refusing(_ message: Outgoing, _ reason: String) -> [ServerMessage] {
        dropped(message) + [.error(reason)]
    }

    /// `dropped` for a message with a `clientId`, when its session id may be told back.
    private func dropped(_ message: Outgoing) -> [ServerMessage] {
        guard let clientId = message.clientId, Self.isBoundedId(message.sessionId) else { return [] }
        return [.inputState(sessionId: message.sessionId, clientId: clientId, state: .dropped)]
    }

    /// An id the client may be told back: 1 to 128 bytes.
    static func isBoundedId(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count)
    }

    /// The answer to a repeated `clientId`. A send still under way answers when it returns
    /// (`forwardToRepeaters`). One whose write timed out says so again, never "dropped": it
    /// may have landed, and the agent's own word about it follows if it did.
    private func answer(_ repeated: RecentInputs.Repeat, to message: Outgoing, clientId: UUID) -> [ServerMessage] {
        switch repeated {
        case .known(let state): [.inputState(sessionId: message.sessionId, clientId: clientId, state: state)]
        case .underWay: []
        case .uncertain: [.error(Self.mayNotHaveBeenSent)]
        case .otherSession: refusing(message, "invalid message")
        }
    }

    /// Repeats that came while the send was under way get its answer as their own: each
    /// other connection bound to the message, and each repeat waiting without one.
    private func forwardToRepeaters(_ clientId: UUID, _ replies: [ServerMessage], sentBy client: ClientOutbox?) {
        for repeater in compose.inputs[clientId]?.clients ?? [] where repeater !== client {
            replies.forEach { repeater.send($0) }
        }
        compose.repeatWaiters.removeValue(forKey: clientId)?.forEach { $0.continuation.resume(returning: replies) }
    }

    /// A repeat without a connection waits for the first send's answer. A caller that gives up
    /// (its task is cancelled) is let go at once with no answer, so it never waits past its
    /// own cancellation on a send that cannot return (one repeated from inside that send, say).
    private func awaitFirstAnswer(_ clientId: UUID) async -> [ServerMessage] {
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                compose.repeatWaiters[clientId, default: []].append(.init(id: waiter, continuation: continuation))
                // Cancelled before it waited: the handler below may already have found nothing.
                if Task.isCancelled { releaseRepeatWaiter(waiter, of: clientId) }
            }
        } onCancel: {
            Task { await self.releaseRepeatWaiter(waiter, of: clientId) }
        }
    }

    /// Lets the waiting repeat `waiter` go with no answer, if it still waits.
    private func releaseRepeatWaiter(_ waiter: UUID, of clientId: UUID) {
        guard var waiting = compose.repeatWaiters[clientId],
              let index = waiting.firstIndex(where: { $0.id == waiter }) else { return }
        let released = waiting.remove(at: index)
        compose.repeatWaiters[clientId] = waiting.isEmpty ? nil : waiting
        released.continuation.resume(returning: [])
    }

    /// What a repeat of a `clientId` this run does not track gets from the store: nil when the
    /// store holds no such message (or cannot be read: the message is then sent).
    private func storedRepeat(_ clientId: UUID, sessionId: String) -> RecentInputs.Repeat? {
        let earlier: Store.SentInput?
        do {
            earlier = try store.sentInput(clientId)
        } catch {
            log("host: reading the messages sent before failed: \(error)")
            return nil
        }
        guard let earlier else { return nil }
        guard earlier.sessionId == sessionId else { return .otherSession }
        return earlier.state.map(RecentInputs.Repeat.known) ?? .uncertain
    }

    /// A message the agent's journal replay shows it took (`inputState(.delivered)` while the
    /// replay gate holds): a stored row of this session that the last run never heard back
    /// on (unknown, or still queued) now reads as delivered, so a repeat of its id is
    /// answered `delivered`. No client is told: the replay is history. A row the replay does
    /// not settle stays unknown, and a repeat is told the message may not have been sent.
    func settleReplayed(_ clientId: UUID, _ state: InputState, of sessionId: String) {
        guard state == .delivered, compose.inputs[clientId] == nil else { return }
        let earlier: Store.SentInput?
        do {
            earlier = try store.sentInput(clientId)
        } catch {
            log("host: reading the messages sent before failed: \(error)")
            return
        }
        guard let earlier, earlier.sessionId == sessionId, earlier.state == nil || earlier.state == .queued else { return }
        keepSent(clientId, of: sessionId, .delivered)
    }

    /// Keeps what became of a message with a client id in the store (nil: unknown). A store
    /// that cannot write it is logged; the message is not held back for that.
    private func keepSent(_ clientId: UUID, of sessionId: String, _ state: InputState?) {
        do {
            try store.recordSentInput(clientId, sessionId: sessionId, state: state, at: clock())
        } catch {
            log("host: recording a message sent to session \(sessionId) failed: \(error)")
        }
    }

    /// Hands the message to the session's agent, started first when it has none. A message
    /// with a client id is in the store before it goes, with no state: a host that dies
    /// before the answer says "may not have been sent" to a repeat, never sends it twice.
    private func deliver(_ input: AgentInput, to session: SessionInfo, answering: Bool) async -> [ServerMessage] {
        let receipt: SendReceipt
        defer { compose.inputs.sendEnded(input.clientId) }
        if answering { keepSent(input.clientId, of: session.id, nil) }
        let driver: any AgentSession
        do throws(AgentFailure) {
            driver = try await ensureRunning(session)
        } catch {
            return sendFailed(input.clientId, of: session.id, error, mayHaveLanded: false, answering: answering)
        }
        do throws(AgentFailure) {
            receipt = try await driver.send(input)
        } catch {
            let landed = await driver.mayHaveReached(after: error)
            return sendFailed(input.clientId, of: session.id, error, mayHaveLanded: landed, answering: answering)
        }
        // The agent took a message: its conversation exists from here on.
        keepConversation(of: session.id)
        if receipt == .startedTurn { _ = setStatus(of: session.id, to: .working) }
        let reported: InputState = receipt == .queued ? .queued : .delivered
        compose.inputs.note(input.clientId, reported)
        guard answering else { return [] }
        let state = compose.inputs.state(of: input.clientId, or: reported)
        keepSent(input.clientId, of: session.id, state)
        return [.inputState(sessionId: session.id, clientId: input.clientId, state: state)]
    }

    /// A message the agent did not take. One that may have landed (any time-out, or what the
    /// driver says may have reached the agent: `AgentSession.mayHaveReached`, such as a
    /// `notRunning` under a broker) stays tracked as it is, and its stored row stays unknown.
    /// Any other is dropped, and the user is told why in fixed words.
    private func sendFailed(
        _ clientId: UUID, of sessionId: String, _ failure: AgentFailure, mayHaveLanded: Bool, answering: Bool
    ) -> [ServerMessage] {
        log("host: a message to session \(sessionId) was not sent (\(failure.logWord))")
        let timedOut = if case .timedOut = failure { true } else { false }
        if timedOut || mayHaveLanded {
            compose.inputs.sendEnded(clientId)
            return [.error(Self.mayNotHaveBeenSent)]
        }
        compose.inputs.note(clientId, .dropped)
        let reason = Self.paletteHint(failure) ?? failure.message
        guard answering else { return [.error(reason)] }
        if compose.inputs[clientId]?.state == .dropped { keepSent(clientId, of: sessionId, .dropped) }
        return [.inputState(sessionId: sessionId, clientId: clientId, state: .dropped), .error(reason)]
    }

    /// "Use the command palette for /mcp": the driver refused a typed command that only its
    /// palette row may run. The name is one of the drivers' own built-in names, so the hint
    /// quotes nothing the agent wrote; it is cleaned and cut all the same.
    static func paletteHint(_ failure: AgentFailure) -> String? {
        guard case .refused(let reason) = failure, reason.hasPrefix(palettePrefix) else { return nil }
        return TextSanitizer.plain(reason, maxLength: 120)
    }

    // MARK: Mentions

    /// What a client says it mentions, before any of it reaches a driver: only kinds this
    /// version knows (`[Mention].known`), at most `maxMentions`, with bounded names and paths.
    /// An image may name the session's own upload folder by its absolute path; every other
    /// path is relative. The driver checks each file again when it reads it.
    func checkedMentions(_ given: [Mention]?, sessionId: String) -> Result<[Mention], PromptError> {
        let known = (given ?? []).known
        guard known.count <= Self.maxMentions else { return .failure(PromptError(Self.tooManyMentions)) }
        for mention in known {
            guard mention.name.utf8.count <= Self.maxMentionNameBytes, !Self.hasControlCharacters(mention.name) else {
                return .failure(PromptError(Self.invalidMention))
            }
            guard let path = mention.path else { continue }
            guard path.utf8.count <= Self.maxMentionPathBytes else { return .failure(PromptError(Self.invalidMention)) }
            let upload = mention.kind == .image && isUpload(path, of: sessionId)
            guard upload || ClaudeReplies.isRelativePath(path) else { return .failure(PromptError(Self.invalidMention)) }
        }
        return .success(known)
    }

    /// The folder the session's composer uploads are stored in (`AttachmentService`).
    func uploadFolder(of sessionId: String) -> URL {
        attachmentService.configuration.root.appendingPathComponent(sessionId, isDirectory: true)
    }

    /// True when `path` names a file directly inside the session's upload folder: no `..`,
    /// no further folder. The driver opens it without following a symlink.
    func isUpload(_ path: String, of sessionId: String) -> Bool {
        let folder = uploadFolder(of: sessionId).path + "/"
        guard path.hasPrefix(folder) else { return false }
        let name = String(path.dropFirst(folder.count))
        return !name.contains("/") && ClaudeReplies.isRelativePath(name)
    }

    // MARK: Taking a message back

    /// Takes back a message the agent still holds. Always answered: `dropped` when it was
    /// taken back, or never reached an agent that still runs (an unknown id, too); `delivered`
    /// when the agent already took it, or could not say.
    func cancelInput(_ clientId: UUID, in sessionId: String) async -> [ServerMessage] {
        guard isKnown(sessionId) else { return [.error(HostErrorText.unknownSession)] }
        let known = compose.inputs[clientId].flatMap { $0.sessionId == sessionId ? $0 : nil }
        let answer = { (state: InputState) in [ServerMessage.inputState(sessionId: sessionId, clientId: clientId, state: state)] }
        guard let known, known.state != .dropped else { return answer(.dropped) }
        guard known.state != .delivered else { return answer(.delivered) }
        guard let driver = registry.session(sessionId) else {
            compose.inputs.note(clientId, .dropped)
            return answer(.dropped)
        }
        do throws(AgentFailure) {
            try await driver.cancelInput(clientId)
            compose.inputs.note(clientId, .dropped)
            return answer(.dropped)
        } catch {
            log("host: a message to session \(sessionId) could not be taken back (\(error.logWord))")
            return answer(compose.inputs.settled(clientId))
        }
    }

    /// The agent's word about a message: kept, and sent to the connections bound to it.
    func inputStateArrived(_ clientId: UUID, _ state: InputState, of sessionId: String) {
        guard let sent = compose.inputs[clientId], sent.sessionId == sessionId else { return }
        compose.inputs.note(clientId, state)
        let known = compose.inputs.state(of: clientId, or: state)
        keepSent(clientId, of: sessionId, known)
        let answer = ServerMessage.inputState(sessionId: sessionId, clientId: clientId, state: known)
        sent.clients.forEach { $0.send(answer) }
    }

    // MARK: Interrupting

    /// Interrupts the running turn (`interruptTurn`: its pending decisions expire first). A
    /// session without a live agent has none to interrupt: nothing is started for it, and the
    /// answer says so.
    func interruptSession(_ sessionId: String) async -> [ServerMessage] {
        guard isKnown(sessionId) else { return [.error(HostErrorText.unknownSession)] }
        guard liveDriver(sessionId) != nil else { return [.error(Self.noTurnReason)] }
        return await withSession(sessionId) { session in
            try await self.interruptTurn(of: session)
        }
    }
}
