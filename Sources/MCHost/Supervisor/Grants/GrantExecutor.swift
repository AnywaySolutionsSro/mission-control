import Foundation
import MCProtocol

/// How the Supervisor sends what a standing grant covers: the engine's `performGranted`, which
/// takes only the four requests a grant may send and checks the session again first. It is
/// not part of `SupervisorAppAccess`: the brain's tools never hold it.
public struct GrantRequests: Sendable {
    static let noEngine = "the Studio's engine is not running"

    /// The request, and the grant carrying it out (a brief's start uses that grant's claim).
    let send: @Sendable (ClientMessage, UUID) async -> [ServerMessage]
    /// The user's own interrupt of a session ("Revoke and interrupt its sessions"), as their
    /// click sends it; no grant is needed or used.
    let interrupt: @Sendable (String) async -> [ServerMessage]

    init(
        send: @escaping @Sendable (ClientMessage, UUID) async -> [ServerMessage],
        interrupt: @escaping @Sendable (String) async -> [ServerMessage] = { _ in [.error(noEngine)] }
    ) {
        self.send = send
        self.interrupt = interrupt
    }

    /// No engine: every request is refused, so every proposal stays a card.
    public static let none = GrantRequests { _, _ in [.error(noEngine)] }

    /// Through the engine `engine()` gives, which may be gone (then: refused).
    public static func engine(_ engine: @escaping @Sendable () -> HostEngine?) -> GrantRequests {
        GrantRequests(
            send: { request, grant in await engine()?.performGranted(request, grant: grant) ?? [.error(noEngine)] },
            interrupt: { session in await engine()?.handle(.interrupt(sessionId: session)) ?? [.error(noEngine)] })
    }
}

/// What became of a proposal a grant might cover.
enum GrantOutcome: Equatable, Sendable {
    /// It stays a card for the user to act on; `reason` is for the log.
    case card(String)
    /// It was carried out under grant `grantId`.
    case done(grantId: UUID)
}

/// The one place that acts without the user's click (assistant spec §7.3). Every step runs on
/// the Supervisor's actor, in this order:
///
/// 1. `request(for:proposal:)`: the request the action is, or none (it is never a grant's).
/// 2. The gate (`SupervisorService.grantVerdict`, over `GrantGate.evaluate`), after the grants
///    were swept for expiry and ends.
/// 3. The claim, so nothing else carries the card out meanwhile (`claimGranted`): a brief's
///    start is claimed for this grant, a session's message or control is marked sent. A click
///    that claimed first wins, and the proposal stays a card here.
/// 4. The audit row and the use (`GrantStore.recordUse`), written together. It checks again that
///    the grant is live and has room: a grant revoked after the gate stops here. A throw
///    gives the claim back and leaves the card.
/// 5. The request, through the engine (`GrantRequests`), which checks the session again. A
///    revoke after step 4 still stops it: the engine asks `grantMayAct` again at its last
///    moment before a message or control, a start's claim is honoured only while the grant may
///    act (`claimBriefStart`), and a start's agent is not launched once it may not
///    (`HostEngine.begin`). A session already launched when its grant is revoked with "Revoke and
///    interrupt" is interrupted once recorded (`interruptOnStart`).
/// 6. The proposal is `done, doneBy: .grant(id)`. A refused request gives the claim back and
///    leaves the card; its use stays counted and audited.
enum GrantExecutor {
    static let notGrantable = "no grant covers this kind of proposal"
    static let refused = "the gate keeps it a card"
    static let notUsable = "the grant could not be used"

    /// The one request each grantable action is, as a click would send it. A brief starts in
    /// exactly its own mode, isolation, model and effort, for Claude Code only, from its record;
    /// a message is plain text; a control is an interrupt or a compact with no instructions. Nil
    /// for everything else.
    static func request(for action: ThreadAction, proposal: UUID) -> ClientMessage? {
        switch action {
        case .startBrief(let brief):
            guard brief.agent == .claude, SessionBrief.allowedModes.contains(brief.mode) else { return nil }
            return .startSession(
                projectPath: "", prompt: brief.prompt, permissionMode: brief.mode, agent: .claude, model: brief.model,
                effort: brief.effort, isolation: brief.isolation, origin: StartOrigin(proposal: proposal), title: brief.title)
        case .replyToSession(let sessionId, let text):
            return .sendText(sessionId: sessionId, text: text)
        case .sessionControl(let sessionId, .interrupt, _):
            return .interrupt(sessionId: sessionId)
        case .sessionControl(let sessionId, .compact(nil), _):
            // Instructions are text the brain wrote for the agent: a compact with them stays a card.
            return .runCommand(sessionId: sessionId, command: .compact(instructions: nil))
        default:
            return nil
        }
    }

    /// Whether a grant could ever carry out `action` (the gate decides whether one does).
    static func isGrantable(_ action: ThreadAction) -> Bool {
        request(for: action, proposal: UUID()) != nil
    }

    /// Carries out `record` (of `thread`, a project's path) under a grant when one covers it;
    /// otherwise it stays a card. `message` is the thread message for a session's message or
    /// control, whose card is claimed.
    static func perform(_ record: ProposalStore.Record, in service: isolated SupervisorService) async -> GrantOutcome {
        let action = record.proposal.action
        guard var request = request(for: action, proposal: record.proposal.id) else { return .card(notGrantable) }
        if case .startSession = request { request = request.started(in: record.thread) }
        await service.sweepGrants()
        guard case .perform(let grantId) = await service.grantVerdict(for: action, project: record.thread) else {
            return .card(refused)
        }
        // From here to the request nothing suspends.
        if let refusal = service.claimGranted(record, grant: grantId) { return .card(refusal) }
        do {
            try service.grantStore.recordUse(grantId, proposalId: record.proposal.id, action: action, at: service.clock())
        } catch {
            service.log("supervisor: a grant was not used (\(error)); the proposal stays a card")
            service.releaseGranted(record)
            return .card(notUsable)
        }
        service.grantActs[record.proposal.id] = grantId
        let replies = await service.grantRequests.send(request, grantId)
        service.grantClaims[record.proposal.id] = nil
        if let refusal = replies.lazy.compactMap(\.refusalText).first {
            service.log("supervisor: the engine refused a request under a grant: \(refusal)")
            service.settleAct(record.proposal.id, grant: grantId)
            service.releaseGranted(record)
            return .card(refusal)
        }
        service.finishGranted(record, grantId: grantId)
        service.settleAct(record.proposal.id, grant: grantId)
        return .done(grantId: grantId)
    }
}

extension ClientMessage {
    /// A brief's start in the project `path` (`request(for:)` leaves the path empty).
    func started(in path: String) -> ClientMessage {
        guard case .startSession(_, let prompt, let mode, let agent, let model, let effort, let isolation, let proof, let origin, let title) = self
        else { return self }
        return .startSession(
            projectPath: path, prompt: prompt, permissionMode: mode, agent: agent, model: model, effort: effort, isolation: isolation,
            proof: proof, origin: origin, title: title)
    }
}

extension ServerMessage {
    /// The text of an error or a failure; nil for any other reply.
    var refusalText: String? {
        switch self {
        case .error(let text): text
        case .failure(let error): error.message
        default: nil
        }
    }
}
