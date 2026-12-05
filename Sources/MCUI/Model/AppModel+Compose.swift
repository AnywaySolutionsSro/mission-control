import Foundation
import MCProtocol

/// What a pending chip says about its message: the host's last answer, or how long it has
/// gone without one (spec §8a.1).
public enum PendingPhase: Equatable, Sendable {
    /// Just sent: no line yet.
    case fresh
    /// No answer for `AppModel.sendingAfter`: "Sending…".
    case sending
    /// No answer for `AppModel.unconfirmedAfter`: it may never have arrived ("Send again").
    case unconfirmed
    /// The host could not say whether it reached the agent (`HostErrorCode.outcomeUnknown`):
    /// "May not have been sent". "Send again" sends it under a new id.
    case uncertain
    /// The host wanted Touch ID for its text and none was given: "Not sent". "Send again" asks.
    case unproven
    case queued, delivered, dropped
    /// "Take back" was asked; waiting for the host.
    case takingBack
}

/// A pending message as the conversation draws it.
public struct PendingChip: Equatable, Identifiable, Sendable {
    public let input: SentInput
    public let phase: PendingPhase
    /// "Send again" would act now (`AppModel.canSendAgain`).
    public var offersSendAgain: Bool

    public var id: UUID { input.id }
}

/// The composer always sends (spec §8): Return hands the message to the host at once,
/// whether or not the agent works, and nothing waits for an answer. The message is drawn at
/// once as an echo row in the watched conversation (`OptimisticEcho`, spec §8a.1), with its
/// pending chip, until the conversation shows the host's item for it: the host's item with
/// the same id takes the row over in place. The host's `inputState` says whether the agent
/// took it into the current step or an interrupt dropped it (then "Send again"). There is
/// no local queue: the only holding back is `HeldSends` while the link comes back
/// (`AppModel+Offline`).
extension AppModel {
    /// A chip without an answer says "Sending…" after this long (spec §8a.1).
    public static let sendingAfter = OptimisticEcho.unconfirmedAfter
    /// After this long without an answer it may never have arrived: "Send again".
    public static let unconfirmedAfter: TimeInterval = 30

    /// Sends the selected session's draft, records it in the session's prompt history and
    /// clears the draft; while the link is coming back it is held and sent on reconnect
    /// (`sendText`). Refused (draft kept) when it is blank, the session is gone, or the host
    /// is unreachable for good.
    public func sendComposer() {
        guard canWriteToSession, let id = selection.sessionId,
              sessions.contains(where: { $0.id == id }) else { return }
        closeMentionPicker()
        guard !attachments.hasAttachments(id) else { return sendComposerWithAttachments(id) }
        let text = composerDraft(for: id).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // A command Octopod handles itself (`/context`, `/model opus`) is not sent as text.
        guard !runTypedCommand(text, sessionId: id) else {
            // Recorded when it ran (the draft went), not when it only asked or explained.
            if composerDraft(for: id).isEmpty {
                recordSent(text, in: id)
            }
            return
        }
        // Refused (too many held): the draft and its mentions stay.
        guard sendText(sessionId: id, text: text, mentions: draftMentions(for: id)) else { return }
        clearDraft(for: id)
        recordSent(text, in: id)
        conversationJumpedToLatest()
    }

    /// The pending messages of `sessionId`, oldest first.
    public func pendingInputs(for sessionId: String) -> [SentInput] {
        sentInputs.pending(for: sessionId)
    }

    /// The pending chips of `sessionId`, oldest first. Reads the clock only while a chip
    /// waits for its first answer, so the list is not drawn again every second otherwise.
    public func pendingChips(for sessionId: String) -> [PendingChip] {
        let inputs = sentInputs.pending(for: sessionId)
        let clock = inputs.contains { $0.state == nil } ? now : .distantPast
        return inputs.map { input in
            let phase = Self.phase(of: input, now: clock)
            return PendingChip(input: input, phase: phase, offersSendAgain: canSendAgain(phase))
        }
    }

    /// "Send again" acts on a chip in `phase`: a dropped message (sent under a new id), or
    /// an unconfirmed one only when the host is known to confirm messages and take a
    /// repeated id once (it announced `HostFeature.confirmsInput`, or answered with an
    /// `inputState` on this link: `hostConfirmsInputs`); a host that does neither would type it
    /// twice. Never while nothing can be sent or queued.
    func canSendAgain(_ phase: PendingPhase) -> Bool {
        guard canWriteToSession else { return false }
        let confirms = hostConfirmsInputs || hostFeatures.contains(.confirmsInput)
        return phase == .dropped || phase == .uncertain || phase == .unproven || (phase == .unconfirmed && confirms)
    }

    static func phase(of input: SentInput, now: Date) -> PendingPhase {
        if input.isTakingBack {
            return .takingBack
        }
        if input.isUncertain, input.state == nil {
            return .uncertain
        }
        if input.isUnproven, input.state == nil {
            return .unproven
        }
        switch input.state {
        case .queued: return .queued
        case .delivered: return .delivered
        case .dropped: return .dropped
        case nil:
            let age = now.timeIntervalSince(input.sentAt)
            return age >= unconfirmedAfter ? .unconfirmed : (age >= sendingAfter ? .sending : .fresh)
        }
    }

    /// Sends `text` now, or holds it while the link comes back, under `clientId`. False
    /// when nothing went: a failed link, a blank text, a gone session, or too many held.
    @discardableResult
    func submit(_ text: String, to sessionId: String, clientId: UUID, mentions: [Mention] = []) -> Bool {
        guard canWriteToSession, sessions.contains(where: { $0.id == sessionId }),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // While the link is coming back, the message waits (`AppModel+Offline`).
        guard !holdsSends else {
            return hold(text, to: sessionId, clientId: clientId, mentions: mentions)
        }
        deliver(text, to: sessionId, clientId: clientId, mentions: mentions)
        return true
    }

    /// Sends `text` and its mentions (none: `nil` on the wire) to the session now and shows
    /// its echo and chip: one message in the outbox, nothing awaited.
    func deliver(_ text: String, to sessionId: String, clientId: UUID, mentions: [Mention] = []) {
        let input = SentInput(id: clientId, text: text, sentAt: clock(), mentions: mentions)
        sentInputs = sentInputs.adding(input, to: sessionId)
        showEcho(of: input, in: sessionId)
        let make: @MainActor @Sendable (PresenceProof?) -> ClientMessage = { proof in
            ClientMessage.sendText(
                sessionId: sessionId, text: text, clientId: clientId, mentions: mentions.isEmpty ? nil : mentions, proof: proof)
        }
        // Text the host takes from a laptop only with a proof (`TextPresence`): Touch ID first,
        // showing the exact text. Declined, the message is not sent and its chip says so.
        guard textNeedsPresence(text, sessionId: sessionId) else { return onSend(make(nil)) }
        sendProven(.message(sessionId: sessionId, text: text), reason: Self.textReason(text), declined: { [weak self] in
            self?.messageNotConfirmed(clientId, in: sessionId)
        }, make)
    }

    /// "Take back" on a message the agent holds for its next step: the host is asked to
    /// cancel it, and the chip says so until it answers (`applyInputState`).
    public func cancelSent(_ id: UUID, sessionId: String) {
        guard connection == .connected, let input = sentInputs.input(id, in: sessionId), input.state == .queued,
              !input.isTakingBack else { return }
        sentInputs = sentInputs.takingBack(id, in: sessionId)
        onSend(.cancelInput(sessionId: sessionId, clientId: id))
    }

    /// "Send again" on a message an interrupt dropped (sent anew, under a new `clientId`),
    /// or one never confirmed (sent again under the same one, which the host takes once).
    /// The chip goes only once the message is sent or queued.
    public func sendAgain(_ id: UUID, sessionId: String) {
        guard canWriteToSession, let input = sentInputs.input(id, in: sessionId) else { return }
        let phase = Self.phase(of: input, now: clock())
        guard canSendAgain(phase) else { return }
        let before = sentInputs
        let newId = phase == .dropped || phase == .uncertain ? UUID() : id
        sentInputs = sentInputs.removing(id, from: sessionId)
        guard submit(input.text, to: sessionId, clientId: newId, mentions: input.mentions) else {
            sentInputs = before
            return
        }
        // Sent anew: the old echo gives way to the new one (or to the queued message's).
        if newId != id {
            removeEchoes([input.itemId], in: sessionId)
        }
    }

    // MARK: Host answers

    /// What became of a sent message. A delivered one keeps its chip, marked, until the
    /// conversation shows it (`noteShown`) or the turn ends. A message being taken back
    /// that the host dropped comes back into the composer, after what is there, with its mentions.
    func applyInputState(sessionId: String, clientId: UUID, state: InputState) {
        // Only the live link's answers count: one arriving as the link drops is not trusted.
        guard connection == .connected else { return }
        hostConfirmsInputs = true
        link.confirmsInputs = true
        guard let input = sentInputs.input(clientId, in: sessionId) else { return }
        guard input.isTakingBack, state == .dropped else {
            sentInputs = sentInputs.applying(state, clientId: clientId, in: sessionId)
            return
        }
        sentInputs = sentInputs.removing(clientId, from: sessionId)
        removeEchoes([input.itemId], in: sessionId)
        returnToComposer(input.text, mentions: input.mentions, in: sessionId)
    }

    /// The host could not say whether a message reached the agent (`outcomeUnknown`: its
    /// write timed out, or its broker link went away). A chip still waiting for its answer
    /// reads "May not have been sent", never "Not delivered": it may be in the conversation.
    /// "Send again" sends it under a new id, as the host will not send this one again. A chip
    /// with an answer keeps it, and the agent's later word on the message replaces this.
    func messageMayNotHaveBeenSent(_ clientId: UUID, in sessionId: String) {
        guard let input = sentInputs.input(clientId, in: sessionId), input.state == nil, !input.isTakingBack else { return }
        sentInputs = sentInputs.markingUncertain(clientId, in: sessionId)
    }

    /// The host refused a message (or, before `outcomeUnknown`, could not say whether it
    /// landed). A chip still waiting for its answer reads as dropped, so "Send again" sends
    /// it under a new id, which the host takes, instead of repeating one the host will not
    /// send again. A chip with an answer keeps it.
    func messageNotConfirmed(_ clientId: UUID, in sessionId: String) {
        guard let input = sentInputs.input(clientId, in: sessionId), input.state == nil, !input.isTakingBack else { return }
        sentInputs = sentInputs.applying(.dropped, clientId: clientId, in: sessionId)
    }

    /// Puts a message that was not sent back into the composer, after what is there, with its
    /// mentions.
    func returnToComposer(_ text: String, mentions: [Mention], in sessionId: String) {
        let draft = composerDraft(for: sessionId)
        setComposerDraft(draft.isEmpty ? text : draft + "\n" + text, for: sessionId)
        composerMentions[sessionId] = mentions.reduce(composerMentions[sessionId] ?? []) {
            DraftMentions.adding($1, to: $0)
        }
    }

    /// The link dropped or a snapshot replaced what the client knew: answers in flight may
    /// be lost. Mode switches go back, take-backs can be asked again, and whether the host
    /// confirms messages is learnt anew.
    func linkReset() {
        dropModeChanges()
        hostConfirmsInputs = false
        let next = sentInputs.withoutTakeBacks()
        if next != sentInputs {
            sentInputs = next
        }
    }

    /// Items received for `sessionId` take the chips of the messages they show (a reset
    /// only by id: it resends what may have matched already). A message shown under the
    /// host's own id loses its echo too; after a reset, so does every echo without a chip.
    func noteShown(_ items: [TimelineItem], in sessionId: String, reset: Bool) {
        let before = sentInputs.pending(for: sessionId)
        let next = sentInputs.shown(by: items, in: sessionId, matchingText: !reset)
        if next != sentInputs {
            sentInputs = next
            let kept = Set(next.pending(for: sessionId).map(\.id))
            removeEchoes(before.filter { !kept.contains($0.id) }.map(\.itemId), in: sessionId)
        }
        if reset {
            removeEchoesWithoutChips(in: sessionId)
        }
    }

    /// After the sessions change: chips of sessions that ended (gone or done) go, and a
    /// session that no longer works has taken what it was given.
    func reconcileSentInputs() {
        let live = Set(sessions.filter { $0.status != .done }.map(\.id))
        var next = sentInputs.keeping(live.contains)
        for session in sessions where session.status != .working {
            next = next.settled(in: session.id)
        }
        if next != sentInputs {
            sentInputs = next
        }
        // A settled message keeps its echo until the host's item comes; an ended session's go.
        for id in timelines.keys where !live.contains(id) {
            removeEchoesWithoutChips(in: id)
        }
    }
}
