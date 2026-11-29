import Foundation
import MCCore
import MCProtocol

/// Client messages: the dispatch of every `ClientMessage`, and deciding.
extension HostEngine {
    /// Replies for the requesting client only. Broadcast events reach every client through
    /// its subscription; `hello` is answered by `subscribe(from:)`. `client` is the requesting
    /// connection's outbox, for what comes later than the reply: timeline pushes (a watch
    /// needs it) and supervisor updates.
    public func handle(_ message: ClientMessage, client: ClientOutbox? = nil) async -> [ServerMessage] {
        // A laptop's sensitive requests need a fresh presence proof (`HostEngine+Presence`).
        if let refusal = presenceRefusal(message, client: client) { return [refusal] }
        switch message {
        case .hello:
            return []
        case .ping(let nonce):
            return [.pong(nonce: nonce)]
        case .relayHello:
            // Honoured only as a connection's first line (`ControlServer`), never here.
            return [.error("unexpected relay hello")]
        case .decide(let id, let verdict, let text, _, _, _, _):
            // Scope, form and mode switch belong to structured sessions: this engine decides
            // the one request, which is never more than the client asked for.
            return decideChecked(id: id, verdict: verdict, message: text)
        case .answerQuestion(let id, let answers):
            return answerQuestion(id: id, answers: answers)
        case .startSession(
            let projectPath, let prompt, let mode, let agent, let model, let effort, let isolation, _, let origin, let title):
            // An older client sends no mode (its sessions ask through the rules) and no
            // agent (it starts Claude Code).
            return await startSession(
                NewSession(
                    projectPath: projectPath, prompt: prompt, mode: mode ?? .rules, agent: agent ?? .claude,
                    model: model, effort: effort, isolation: isolation ?? .sameCheckout, origin: origin, title: title))
        case .renameSession(let sessionId, let title):
            return renameSession(sessionId, title: title)
        case .sendText(let sessionId, let text, let clientId, let mentions, let queue):
            let message = Outgoing(sessionId: sessionId, text: text, clientId: clientId, mentions: mentions, queue: queue)
            return await sendText(message, client: client)
        case .sendNow:
            // The TUI's "send now": a message sent while the agent works is taken at once.
            return [.error(Self.structuredUnavailable)]
        case .interrupt(let sessionId):
            return await interruptSession(sessionId)
        case .retire(let sessionId):
            return await retire(sessionId)
        case .answerTrustPrompt(let sessionId, let trust, _):
            return await answerTrustPrompt(sessionId, trust: trust)
        case .resumeSession(let sessionId):
            return await resumeInterrupted(sessionId)
        case .listProjects:
            return [.projects(scanProjects())]
        case .openProject, .closeProject, .refreshProjectSummary, .requestIdeas, .acceptIdea, .dismissIdea, .dismissProposal,
             .sendThreadMessage, .openSupervisor, .closeSupervisor, .sendSupervisorMessage:
            guard let supervisor else { return [.error("supervisor not available")] }
            return await supervisor.handle(message, client: client)
        case .fetchProjectLogo, .findProjectLogos, .setProjectLogo:
            return await handleLogos(message)
        case .scanLeftovers, .cleanUpLeftovers:
            return await handleHousekeeping(message)
        case .listProjectSources, .previewProjectSource, .browseDirectory, .addProjectSource, .removeProjectSource:
            return await handleSources(message)
        case .watchTimeline(let sessionId, let after):
            return await watchTimeline(sessionId: sessionId, after: after, client: client?.timelineClient)
        case .unwatchTimeline(let sessionId):
            return await unwatchTimeline(sessionId: sessionId, client: client?.timelineClient)

        case .listAgents, .listConversations, .setSessionModel, .restartSession, .resumeConversation, .beginLogin,
             .submitLoginCode, .cancelLogin, .updateAgent:
            return await handleLifecycle(message)
        case .gitStatus(let target):
            return await gitStatus(target)
        case .previewGitAction(let target, let action):
            return await previewGitAction(target, action)
        case .confirmGitAction(let token):
            return await confirmGitAction(token)

        case .listChanges, .fileDiff, .readFile:
            return await handleReview(message)

        case .watchHealth, .unwatchHealth:
            // Served per connection by `ControlServer` when the host has a `HealthMonitor`.
            return [.error(HealthWatch.unavailable)]
        case .watchPorts, .unwatchPorts, .authorizeForward:
            // Served by the control server's `PortWatcher`, per connection.
            return [.error("ports not available")]

        case .listArtifacts, .pinArtifact, .unpinArtifact, .readArtifactChunk, .prepareArtifactDownload,
             .readDownloadChunk, .releaseArtifactDownload:
            // Downloads and rate limits are per connection; a caller without one shares one.
            return await handle(message, client: client?.id ?? ArtifactService.sharedClient)
        case .beginAttachment, .attachmentChunk, .endAttachment, .cancelAttachment:
            return await attachmentReplies(message, client: client?.id ?? ArtifactService.sharedClient)
        case .runCommand(_, let command, _) where command.isUnknown:
            // A newer client's command, or one with an argument this host cannot read.
            return [.error(Self.unsupportedCommand)]
        case .runCommand(let sessionId, let command, _):
            return await runCommand(command, in: sessionId, client: client)
        case .setSessionMode(let sessionId, let mode, _):
            return await setSessionMode(mode, of: sessionId)
        case .searchFiles(let sessionId, let query, let requestId):
            return await searchFiles(query, in: sessionId, requestId: requestId, client: client?.id ?? ArtifactService.sharedClient)
        case .cancelInput(let sessionId, let clientId):
            return await cancelInput(clientId, in: sessionId)
        case .openInTerminal, .returnFromTerminal:
            // The terminal hand-off: answered once the engine serves it.
            return [.error(Self.structuredUnavailable)]
        }
    }

    /// The answer to a structured-session message this engine cannot serve yet.
    static let structuredUnavailable = "not available"
    /// The answer to a `runCommand` whose command this host does not know.
    static let unsupportedCommand = "unsupported command"

    /// The first decision wins. Deciding again, or deciding a decision that expired, returns
    /// the current record to this client only and creates no event.
    func decide(id: UUID, verdict: Verdict, message: String?, by decider: DecidedBy = .user) -> [ServerMessage] {
        do {
            let wasPending = try store.pendingDecisions().contains { $0.id == id }
            let reason = message.map { TextSanitizer.plain($0, maxLength: Self.maxMessageLength) }
            guard let record = try store.resolve(id: id, verdict: verdict, by: decider, reason: reason, at: clock()) else {
                return [.error("unknown decision")]
            }
            // Any hook still attached gets the stored verdict, even when the record was
            // resolved behind the engine's back (another process wrote the store).
            let input = waiters.input(for: id)
            hooksInProject.remove(id)
            for waiter in waiters.removeAll(for: id) {
                waiter.resume(returning: Self.reply(for: record, input: input))
            }
            guard wasPending else { return [.event(seq: lastSeq, .decisionResolved(record))] }
            announceResolution(record)
            return []
        } catch {
            log("host: deciding failed: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// The decision already took effect, so a failure to announce it is only logged:
    /// clients catch up from their next snapshot.
    func announceResolution(_ record: DecisionRecord) {
        do {
            try emit(.decisionResolved(record))
            try settle(sessionId: record.sessionId)
        } catch {
            log("host: announcing a decision failed (clients catch up on reconnect): \(error)")
        }
    }
}
