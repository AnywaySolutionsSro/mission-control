import Foundation
import MCProtocol

/// What a standing grant may send (`GrantExecutor`): the engine side. It takes only four
/// requests and checks the session again at once before each, as the client's own checks
/// would at a click (S10: a grant skips the client's `controlAvailability`):
///
/// - a brief's start: Claude Code, in `plan` or `rules` mode, from one proposal record, with no
///   proof, batch or revision; then every check of a click's start applies (`startSession`),
///   and it uses the claim the grant made (`SupervisorService.claimGranted`).
/// - a message to a session: plain text, to an idle session, marked as the Supervisor's in the
///   session's conversation (`markGrantAuthored`);
/// - an interrupt: of a working session;
/// - a compact with no instructions: of an idle session.
///
/// A prompt or message that opens with `/` or holds an `@` mention is refused (`GrantText`).
/// A message or a control asks the Supervisor last whether the grant may still act.
///
/// A message or a compact is refused, too, for a session whose mode has since widened past
/// `rules` (`acceptEdits`, `bypass`): the session's current mode is read at use time.
///
/// A session's message or control is refused unless the session is listed, structured, its
/// agent runs, it is not paused, shows no trust question and waits on no approval or
/// question. A grant never answers any of those: no request here is a decision.
extension HostEngine {
    static let notGrantRequest = "a grant cannot send that"
    static let grantSessionState = "the session is not in a state a grant may act on"

    /// `grant` is the grant sending it: a brief's start uses that grant's claim of the brief.
    public func performGranted(_ request: ClientMessage, grant: UUID) async -> [ServerMessage] {
        switch request {
        case .startSession(let path, let prompt?, let mode?, .claude?, let model, let effort, let isolation?, nil, let origin?, let title)
            where origin.proposalId != nil && origin.messageId == nil && origin.ideaId == nil && origin.batch == nil
            && origin.revision == nil && SessionBrief.allowedModes.contains(mode):
            if let refusal = GrantText.refusal(prompt) { return [.error(refusal)] }
            // As a local click's start (no proof is asked of the Studio itself), with the grant's claim.
            return await startSession(NewSession(
                projectPath: path, prompt: prompt, mode: mode, agent: .claude, model: model, effort: effort, isolation: isolation,
                origin: origin, title: title, grant: grant))
        case .sendText(let sessionId, let text, nil, nil, nil, nil):
            if let refusal = GrantText.refusal(text) { return [.error(refusal)] }
            // Its own id, marked as the Supervisor's before it is sent, so the conversation shows
            // it as the Supervisor's, never as the user's (`TimelineItem.author`).
            let clientId = UUID()
            let marked = ClientMessage.sendText(sessionId: sessionId, text: text, clientId: clientId, mentions: nil, queue: nil)
            return await performGrantedControl(marked, sessionId: sessionId, working: false, grant: grant, author: clientId)
        case .interrupt(let sessionId):
            return await performGrantedControl(request, sessionId: sessionId, working: true, grant: grant)
        case .runCommand(let sessionId, .compact(nil), nil, nil):
            return await performGrantedControl(request, sessionId: sessionId, working: false, grant: grant)
        default:
            return [.error(Self.notGrantRequest)]
        }
    }

    /// A message or a control: the grant must still be allowed to act, asked last before
    /// `handle` with no suspension after it, and the session must be in the state it needs.
    /// A message's `author` id is marked (`markGrantAuthored`) after the last check and before
    /// it is sent; a mark that cannot be stored refuses the message.
    private func performGrantedControl(
        _ request: ClientMessage, sessionId: String, working: Bool, grant: UUID, author: UUID? = nil
    ) async -> [ServerMessage] {
        guard await supervisor?.grantMayAct(grant) == true else { return [.error(SupervisorService.grantEnded)] }
        if let refusal = grantedSessionRefusal(sessionId, working: working) { return refusal }
        if let author, !(await markGrantAuthored(author, sessionId: sessionId)) { return [.error(HostErrorText.storeFailure)] }
        return await handle(request, client: nil)
    }

    /// Marks the user message that `clientId` will carry in `sessionId` as the Supervisor's: in
    /// the store (so a conversation read again after a restart keeps it) and in the timeline.
    /// False, logged, when the store cannot keep it.
    func markGrantAuthored(_ clientId: UUID, sessionId: String) async -> Bool {
        let itemId = clientId.uuidString.lowercased()
        do {
            try TimelineAuthorStore(store: store).mark(.supervisor, sessionId: sessionId, itemId: itemId, at: clock())
        } catch {
            log("host: cannot mark a grant's message as the Supervisor's: \(error)")
            return false
        }
        await timeline?.markAuthor(.supervisor, sessionId: sessionId, itemIds: [itemId])
        return true
    }

    /// Before a session's history is seeded: the marks its store keeps, so the history shows
    /// the Supervisor's messages as its own. A store that cannot be read is logged.
    func restoreAuthors(of sessionId: String) async {
        guard let timeline else { return }
        do {
            let marks = try TimelineAuthorStore(store: store).marks(sessionId: sessionId)
            for author in Set(marks.map(\.author)) {
                await timeline.markAuthor(author, sessionId: sessionId, itemIds: marks.filter { $0.author == author }.map(\.itemId))
            }
        } catch {
            log("host: cannot read who sent session \(sessionId)'s messages: \(error)")
        }
    }

    /// Whether the start `request` may still launch its agent: always for a client's start; for a
    /// grant's, only while that grant may act (`SupervisorService.grantMayAct`).
    func grantStartMayLaunch(_ request: NewSession) async -> Bool {
        guard let grant = request.grant else { return true }
        return await supervisor?.grantMayAct(grant) == true
    }

    /// A raw `sendText` from a client whose exact text a grant sent to that session a moment ago
    /// (an older client's proposed-message card, which shows no host mark): refused, so the
    /// message goes once.
    func grantedDuplicateRefusal(_ sessionId: String, text: String, client: ClientOutbox?) -> [ServerMessage]? {
        guard client != nil, let supervisor,
              supervisor.grantedReplies.sentRecently(sessionId: sessionId, text: text, now: clock()) else { return nil }
        return [.error(SupervisorService.replyAlreadySent)]
    }

    /// Nil when a grant may message or control the session now: `working` for an interrupt,
    /// idle otherwise. A store that cannot be read refuses.
    func grantedSessionRefusal(_ sessionId: String, working: Bool) -> [ServerMessage]? {
        guard let session = (try? session(sessionId)) ?? nil, session.drive == .structured, liveDriver(sessionId) != nil,
              drive.paused[sessionId] == nil, session.status == (working ? .working : .idle),
              let pending = try? store.pendingDecisions(), !pending.contains(where: { $0.sessionId == sessionId })
        else { return [.error(Self.grantSessionState)] }
        // A grant may start only `plan` or `rules` sessions, which ask before they act. One since
        // widened (accept edits, bypass) would carry out a grant's message or compact without
        // asking: refused, read at use time. An interrupt only stops it, and still goes (SEC2).
        if !working, session.permissionMode.runNeedsPresence { return [.error(Self.grantWideMode(session.permissionMode))] }
        return nil
    }

    /// Why a grant's message or compact was refused for a session that no longer asks first.
    static func grantWideMode(_ mode: PermissionMode) -> String {
        "the session now runs in \(mode.rawValue) mode, which does not ask before acting: a grant may not message or compact it"
    }
}
