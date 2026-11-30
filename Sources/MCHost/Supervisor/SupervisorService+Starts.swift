import Foundation
import MCProtocol

/// Sessions started from the supervisor's proposals (W4-FIX). The user's click starts the
/// session through `startSession` as any other; its `origin` lets the host remember which
/// proposal it was, so the card is never startable again, on any client.
extension SupervisorService {
    static let alreadyStarted = "that proposal already started a session"

    /// Why a start from `origin` is refused (its proposal already started a session), or nil.
    /// A start of a session brief's record is claimed here when it is not refused
    /// (`claimBriefStart`): the engine then either records it (`recordStart`) or, when the
    /// launch failed before any agent started, releases it (`releaseStart`).
    /// `grant` is the grant whose own claim this start uses (`GrantExecutor`); nil for a click.
    public func startRefusal(_ origin: StartOrigin, projectPath: String, grant: UUID? = nil) -> String? {
        if let refusal = v1StartRefusal(origin, projectPath: projectPath) { return refusal }
        guard let proposal = origin.proposalId else { return nil }
        // A revision the start names must be stored (the engine checks its content first).
        if let revision = origin.revision {
            do {
                guard try storedBrief(proposal, index: origin.briefIndex ?? 0, revision: revision) != nil else { return Self.unknownProposal }
            } catch {
                log("supervisor: reading a brief's revision failed: \(error)")
                return HostErrorText.storeFailure
            }
        }
        // Last, so nothing else refuses a start after its claim. It fails closed.
        return claimBriefStart(proposal, brief: origin.briefIndex ?? 0, projectPath: projectPath, grant: grant)
    }

    /// The start failed after its agent may have started: a brief's claim stays and its
    /// proposal turns stale.
    public func abandonStart(_ origin: StartOrigin) {
        guard let proposal = origin.proposalId else { return }
        abandonBriefStart(proposal)
    }

    /// The start failed before any agent started: a brief's claim is given back.
    public func releaseStart(_ origin: StartOrigin) {
        guard let proposal = origin.proposalId else { return }
        releaseBriefStart(proposal, brief: origin.briefIndex ?? 0)
    }

    /// Why a v1 or v2 start (a message's or an idea's) is refused: it started already, or the
    /// starts cannot be read (it fails closed, as every other start path does).
    private func v1StartRefusal(_ origin: StartOrigin, projectPath: String) -> String? {
        guard origin.messageId != nil || origin.ideaId != nil else { return nil }
        do {
            let starts = try ledger.starts(projectPath: projectPath)
            let message = try origin.messageId.flatMap { try ledger.message(id: $0, projectPath: projectPath) }
            // A message's start includes its idea's (`SupervisorStore.decorate`).
            let started = message?.started != nil || origin.ideaId.flatMap { starts[$0] } != nil
            return started ? Self.alreadyStarted : nil
        } catch {
            log("supervisor: reading proposal starts failed: \(error)")
            return HostErrorText.storeFailure
        }
    }

    /// Records that `origin` started `sessionId` in `projectPath`, and pushes the proposal's
    /// message and idea to the project's clients with it. Only a session proposal of this
    /// project's thread and an idea of this project are recorded; anything else is ignored.
    public func recordStart(_ origin: StartOrigin, sessionId: String, projectPath: String) async {
        if let proposal = origin.proposalId {
            await recordBriefStart(proposal, brief: origin.briefIndex ?? 0, sessionId: sessionId, projectPath: projectPath)
        }
        do {
            let message = try origin.messageId
                .flatMap { try ledger.message(id: $0, projectPath: projectPath) }
                .flatMap { Self.isSessionProposal($0) ? $0 : nil }
            let ideas = try [origin.ideaId, message?.proposedIdeaId].compactMap { $0 }
                .compactMap { try ledger.idea(id: $0) }
                .filter { $0.projectPath == projectPath }
            let now = clock()
            if let message {
                try ledger.recordStart(message.id, kind: .message, projectPath: projectPath, sessionId: sessionId, at: now)
            }
            for idea in ideas {
                try ledger.recordStart(idea.id, kind: .idea, projectPath: projectPath, sessionId: sessionId, at: now)
            }
            try push(messageId: message?.id, ideaIds: ideas.map(\.id), projectPath: projectPath)
        } catch {
            log("supervisor: recording a proposal start failed: \(error)")
        }
    }

    /// Dismisses a session proposal of this project's thread that has not started one: it
    /// is recorded like a start (with no session), so it is never startable again.
    func dismissProposal(_ messageId: UUID, projectPath: String) -> [ServerMessage] {
        do {
            guard let message = try ledger.message(id: messageId, projectPath: projectPath),
                  Self.isSessionProposal(message)
            else { return [.error("unknown proposal")] }
            guard message.started == nil else { return [.error(Self.alreadyStarted)] }
            try ledger.recordStart(message.id, kind: .dismissed, projectPath: projectPath, sessionId: "", at: clock())
            try push(messageId: message.id, ideaIds: [], projectPath: projectPath)
            return []
        } catch {
            log("supervisor: dismissing a proposal failed: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    static func isSessionProposal(_ message: ThreadMessage) -> Bool {
        guard message.role == .supervisor, case .startSession? = message.action else { return false }
        return true
    }

    /// The started message and ideas, as clients now see them; with an idea carried out,
    /// every thread proposal of it changes too.
    private func push(messageId: UUID?, ideaIds: [UUID], projectPath: String) throws {
        let changed = try ledger.thread(projectPath: projectPath).filter { message in
            message.id == messageId || message.proposedIdeaId.map(ideaIds.contains) == true
        }
        for message in changed {
            broadcast(.threadMessage(message), to: projectPath)
        }
        for id in ideaIds {
            if let idea = try ledger.idea(id: id) { broadcast(.ideaUpdated(idea), to: projectPath) }
        }
    }
}
