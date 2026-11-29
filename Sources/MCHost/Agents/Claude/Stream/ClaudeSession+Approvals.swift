import Foundation
import MCProtocol

/// A request the CLI waits on, as it was shown: what an answer is checked against.
struct OpenRequest: Sendable {
    /// The event the mapper made of it, with the tool's input exactly as the CLI sent it.
    let shown: ApprovalRequest
    /// The CLI's `permission_suggestions`. Only the session-scoped ones can ever go back.
    let suggestions: [JSONValue]
    /// A digest of the request's line: with its id, what the answer's write id is made of.
    let digest: String
}

/// The "no" to a request this host cannot show: the request's id, the digest of its line
/// (for the write id), and the line to write.
struct Refusal: Sendable {
    let id: String
    let digest: String
    let message: ClaudeOutbound
}

/// A refusal that a fold found no answer to, and its place among them.
struct OwedRefusal: Sendable {
    let order: Int
    let refusal: Refusal
}

/// The most recent ids of a kind, in the order they came.
struct RecentIds: Sendable {
    let limit: Int
    private(set) var all: [String] = []
    private var known: Set<String> = []

    init(limit: Int) {
        self.limit = limit
    }

    func contains(_ id: String) -> Bool {
        known.contains(id)
    }

    mutating func insert(_ id: String) {
        guard known.insert(id).inserted else { return }
        all.append(id)
        if all.count > limit { known.remove(all.removeFirst()) }
    }

    mutating func remove(_ id: String) {
        guard known.remove(id) != nil else { return }
        all.removeAll { $0 == id }
    }
}

/// The CLI's requests and their answers (spec §5, §7.1).
///
/// An answer goes out only for a request the live process sent and that is still open, and
/// once. An allow, a question's answers and an accepted form need a request that was shown
/// in full; anything else can only be denied. An answer that does not fit its request is
/// refused and the request stays open. No error path writes an allow.
extension ClaudeSession {
    static let unknownRequest = "unknown request"
    /// The request was open once and has its answer: from this session, or in its journal.
    static let alreadyAnswered = "already answered"
    /// An answer to the request was written and may have landed: only that answer goes again.
    static let answerPending = "answer pending"
    /// The id is open, but for another request than the one the answer was made for.
    static let requestChanged = "request changed"
    /// Answered requests that are remembered, and refusals one fold may owe.
    static let maxClosedRequests = 1_024
    static let maxOwedRefusals = 128
    static let doesNotFit = "answer does not fit the request"
    static let denyOnly = "the request can only be denied"
    static let defaultDenial = "The user denied this request."
    /// What the CLI is told about a request Octopod could not show.
    static let refusedDenial = "Octopod could not show this request, so it was denied."
    static let maxDenialBytes = 4 << 10
    /// The modes approving a plan may switch to. Never bypass.
    static let planSwitchModes: Set<PermissionMode> = [.rules, .acceptEdits]

    /// What goes on the wire for an answer, and the mode to switch to after it.
    struct Reply: Equatable {
        let message: ClaudeOutbound
        var switchMode: PermissionMode?
    }

    // MARK: Requests

    /// A `control_request` of the CLI's. One the mapper shows becomes an open request. Any
    /// other is refused at once, so the CLI never waits on something nobody can see:
    /// - a subtype Octopod does not handle gets an error;
    /// - an id that is already open is denied, and the request shown under that id is
    ///   withdrawn (what the user reads may no longer be what the CLI asks);
    /// - past the mapper's bound on open requests, the new one is denied.
    func asked(_ id: String, _ request: ClaudeControlRequest, digest: String, at now: Date) {
        let events = mapper.map(.controlRequest(id: id, request), at: now)
        if case .approval(let mapped)? = events.first {
            // Shown with the digest of its line: an answer names the request it was made for.
            let shown = mapped.with(digest: digest)
            open[id] = OpenRequest(shown: shown, suggestions: Self.suggestions(of: request), digest: digest)
            // The CLI uses the id again: this request has no answer yet.
            closed.remove(id)
            pendingAnswers[id] = nil
            place(id)
            return emit([.approval(shown)] + events.dropFirst())
        }
        count("refused-request")
        open[id] = nil
        pendingAnswers[id] = nil
        var told = mapper.withdraw(id)
        if case .other = request { told.append(.notice(.warning(Self.unsupportedRequestWarning))) }
        emit(told)
        // Written from a task of its own, one refusal after the other: a process that does
        // not read its input must not stop the reading of its output. Such a process is
        // stopped by the first write that times out; the bound on the queue only keeps a
        // flood from growing it meanwhile.
        let refusal = Refusal(id: id, digest: digest, message: Self.refusal(of: request, id: id))
        // While a journal is folded nothing is written: the refusal may be further on in it.
        guard !restoring else { return owe(refusal) }
        guard refusals.count < Self.maxQueuedRefusals else { return unresponsive() }
        refusals.append(refusal)
        pendingRefusals.insert(id)
        place(id)
        refuse()
    }

    /// Notes where in the journal the request `id` was asked: the journal is never cut past
    /// a request that still needs its answer. A fold knows the record's number; live, the
    /// reading task asks the transport once the line is handled (`afterLine`).
    private func place(_ id: String) {
        if restoring {
            places[id] = foldingSeq
        } else {
            unplaced.append(id)
        }
    }

    /// A refusal the journal holds no answer to so far. At most `maxOwedRefusals` are kept:
    /// a request past that gets no answer from this host, and the user is told once. That a
    /// journal holds many of them says nothing about whether the process reads its input,
    /// so it never ends the session.
    private func owe(_ refusal: Refusal) {
        let id = refusal.id
        guard owed[id] != nil || owed.count < Self.maxOwedRefusals else {
            if !owedOverflowed { emit([.notice(.warning(Self.unanswerableRequestWarning))]) }
            owedOverflowed = true
            return count("refusal-not-owed")
        }
        owedCount += 1
        owed[id] = OwedRefusal(order: owedCount, refusal: refusal)
        pendingRefusals.insert(id)
        place(id)
    }

    /// After a fold, on a session that runs and is read: what is still owed is written, in
    /// the order the requests came.
    func settle() {
        refusals += owed.values.sorted { $0.order < $1.order }.map(\.refusal)
        owed = [:]
        refuse()
    }

    /// Writes the refusals that wait, unless a task already does.
    func refuse() {
        guard !isRefusing, !refusals.isEmpty else { return }
        isRefusing = true
        Task { await self.writeRefusals() }
    }

    /// A refusal that was written has answered its request. One that could not be written
    /// is not dropped in silence: the CLI still waits, this host has no other "no" for it,
    /// and the user is told (`unanswerable-request`), unless the session is being stopped.
    private func writeRefusals() async {
        while !refusals.isEmpty {
            let next = refusals.removeFirst()
            do throws(AgentFailure) {
                try await write(next.message, digest: next.digest)
                closed.insert(next.id)
            } catch {
                count("refusal-failed")
                if phase == .running, !isStopping { emit([.notice(.warning(Self.unanswerableRequestWarning))]) }
            }
            pendingRefusals.remove(next.id)
            places[next.id] = nil
            await relieve(at: nil)
        }
        isRefusing = false
    }

    private static func suggestions(of request: ClaudeControlRequest) -> [JSONValue] {
        if case .canUseTool(let tool) = request { tool.suggestions } else { [] }
    }

    /// The "no" for a request that is not shown: never an allow.
    static func refusal(of request: ClaudeControlRequest, id: String) -> ClaudeOutbound {
        switch request {
        case .canUseTool: .deny(requestId: id, message: refusedDenial)
        case .elicitation: .elicitationResult(requestId: id, accepted: false, content: nil)
        case .other: .refuse(requestId: id)
        }
    }

    // MARK: Answers

    /// The requests that wait for an answer, oldest first.
    public var openRequests: [AgentRequestID] {
        mapper.openApprovals.map { AgentRequestID(raw: $0) }
    }

    /// The requests that have their answer, oldest first, the most recent
    /// `maxClosedRequests`: answered by this session, or by an earlier host according to the
    /// journal. An engine that restored a session resolves its own records with these.
    public var answeredRequests: [AgentRequestID] {
        closed.all.map { AgentRequestID(raw: $0) }
    }

    /// Answers an open request, once, and writes nothing for any other id. An id that has
    /// its answer already throws `refused("already answered")`; one that is not open for any
    /// other reason (never sent, withdrawn by the CLI) throws `refused("unknown request")`.
    /// After an answer whose write may have landed (`timedOut("write")`, or `notRunning`
    /// under a broker), another answer to that request throws `refused("answer pending")`.
    ///
    /// With a `digest`, the open request must be the one shown with it. The CLI may have
    /// withdrawn that one and sent another under the same id: that one is refused
    /// (`refused("request changed")`), stays open, and nothing is written.
    public func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure) {
        try requireRunning()
        guard let request = open[id.raw], mapper.openApprovals.contains(id.raw), !answering.contains(id.raw) else {
            throw .refused(closed.contains(id.raw) ? Self.alreadyAnswered : Self.unknownRequest)
        }
        if let digest, digest != request.digest { throw .refused(Self.requestChanged) }
        let reply = try Self.reply(to: request, id: id.raw, with: answer)
        // An answer that was written and may have landed stands until it is known not to
        // have: only the same answer goes again (under the same write id), so the process
        // can never get a "yes" and a "no" to one request.
        if let pending = pendingAnswers[id.raw], pending != reply { throw .refused(Self.answerPending) }
        answering.insert(id.raw)
        // A failed write leaves the request open. Under a broker the same answer can be
        // given again; a process of the host's own is gone, and its end withdraws the request.
        defer { answering.remove(id.raw) }
        do throws(AgentFailure) {
            try await write(reply.message, digest: request.digest)
        } catch {
            if mayHaveLanded(error) { pendingAnswers[id.raw] = reply }
            throw error
        }
        pendingAnswers[id.raw] = nil
        open[id.raw] = nil
        places[id.raw] = nil
        mapper.resolved(id)
        closed.insert(id.raw)
        // A full journal that this request held is cut on.
        await relieve(at: nil)
        if let mode = reply.switchMode { await switchMode(to: mode) }
    }

    /// The mode the user chose with a plan's approval. The plan is approved either way: a
    /// switch that fails is a warning, not a failed answer.
    private func switchMode(to mode: PermissionMode) async {
        do {
            _ = try await control(.setPermissionMode(ClaudeLaunch.modeValue(mode)))
        } catch {
            note("mode switch failed: \(error.logWord)")
            emit([.notice(.warning(Self.modeSwitchWarning))])
        }
    }

    /// The line for `answer` to `request`, or `refused` when the answer does not fit it.
    static func reply(to request: OpenRequest, id: String, with answer: ApprovalAnswer) throws(AgentFailure) -> Reply {
        let shown = request.shown
        switch (shown.kind, answer) {
        case (.tool, .deny(let note)), (.plan, .deny(let note)):
            return Reply(message: .deny(requestId: id, message: denial(note)))
        case (.question, .deny), (.question, .skipQuestion):
            return Reply(message: .deny(requestId: id, message: QuestionLimits.skippedReason))
        case (.elicitation, .deny), (.elicitation, .form(accepted: false, _)):
            return Reply(message: .elicitationResult(requestId: id, accepted: false, content: nil))
        case (.tool(_, let input), .allow(let scope, nil)):
            return Reply(message: try allow(id, input: input, scope: scope, request))
        case (.plan(_, let raw), .allow(.once, let mode)):
            return try approval(id, plan: raw, switchingTo: mode, shown)
        case (.question(let prompt?, let raw), .answers(let answers)):
            guard shown.readable, let tidy = prompt.validated(answers),
                  let input = QuestionPrompt.updatedInput(raw: raw, answers: tidy)
            else { throw .refused(doesNotFit) }
            return Reply(message: .allow(requestId: id, updatedInput: input, sessionSuggestions: []))
        case (.elicitation(_, _, let form?, _), .form(accepted: true, let values)):
            guard shown.readable, let checked = FormSchema.validated(values, for: form) else { throw .refused(doesNotFit) }
            // A page to open has no fields, and its acceptance no content.
            let content: JSONValue? = form.fields.isEmpty ? nil : .object(checked)
            return Reply(message: .elicitationResult(requestId: id, accepted: true, content: content))
        default:
            throw .refused(doesNotFit)
        }
    }

    /// A tool's allow sends the tool's own input back, unchanged. "For this session" echoes
    /// the CLI's session-scoped suggestions, and only when it offered one.
    private static func allow(_ id: String, input: JSONValue, scope: DecisionScope, _ request: OpenRequest)
        throws(AgentFailure) -> ClaudeOutbound {
        guard request.shown.readable, case .object = input else { throw .refused(denyOnly) }
        guard scope == .session else { return .allow(requestId: id, updatedInput: input, sessionSuggestions: []) }
        guard request.shown.offersSessionScope else { throw .refused("session scope was not offered") }
        return .allow(requestId: id, updatedInput: input, sessionSuggestions: request.suggestions)
    }

    /// A plan's approval grants what the card showed and nothing else: only the plan's text
    /// goes back, and a plan with a member outside `planMembers` is deny-only.
    private static func approval(_ id: String, plan raw: JSONValue, switchingTo mode: PermissionMode?, _ shown: ApprovalRequest)
        throws(AgentFailure) -> Reply {
        guard shown.readable, case .object(let members) = raw else { throw .refused(denyOnly) }
        guard mode.map(planSwitchModes.contains) ?? true else { throw .refused("mode switch not allowed") }
        let granted = members.filter { $0.key == ClaudeEventMapper.planText }
        return Reply(
            message: .allow(requestId: id, updatedInput: .object(granted), sessionSuggestions: []), switchMode: mode)
    }

    /// The user's note, cleaned and bounded; Octopod's own words when there is none.
    private static func denial(_ note: String?) -> String {
        let text = TextSanitizer.multiline(note ?? "", maxBytes: maxDenialBytes)
        return text.isEmpty ? defaultDenial : text
    }
}
