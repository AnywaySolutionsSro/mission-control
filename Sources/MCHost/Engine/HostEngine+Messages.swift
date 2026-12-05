import Foundation
import MCCore
import MCProtocol

/// Client messages: the dispatch of every `ClientMessage`. Deciding is in `HostEngine+Approvals`.
extension HostEngine {
    /// Replies for the requesting client only. Broadcast events reach every client through
    /// its subscription; `hello` is answered by `subscribe(from:)`. `client` is the requesting
    /// connection's outbox, for what comes later than the reply: timeline pushes (a watch
    /// needs it) and supervisor updates.
    public func handle(_ message: ClientMessage, client: ClientOutbox? = nil) async -> [ServerMessage] {
        // A laptop's sensitive requests need a fresh presence proof (`HostEngine+Presence`).
        // A refused `decide` leaves its decision pending: the client gets it back with the error.
        if let refusal = notesRefusal(message, client: client) ?? presenceRefusal(message, client: client) {
            return [refusal] + stillPending(message)
        }
        // A laptop's input that would wake a wide-mode session needs the user once (`HostEngine+Wake`).
        if let refusal = wakeRefusal(message, client: client) { return [refusal] }
        switch message {
        case .hello:
            return []
        case .ping(let nonce):
            return [.pong(nonce: nonce)]
        case .relayHello:
            // Honoured only as a connection's first line (`ControlServer`), never here.
            return [.error("unexpected relay hello")]
        case .decide(let id, let verdict, let text, _, let scope, let form, let switchMode):
            let wish = DecisionWish(verdict: verdict, message: text, scope: scope, form: form, switchMode: switchMode)
            return await decide(id: id, wish)
        case .answerQuestion(let id, let answers):
            return await answerQuestion(id: id, answers: answers)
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
        case .sendText(let sessionId, let text, let clientId, let mentions, let queue, let proof):
            // A paused session reads its agent no more: the message is refused, saying why.
            if let refusal = pauseRefusal(sessionId) { return refusal }
            // What a grant just sent, sent again from an older client's card: once is enough.
            if let refusal = grantedDuplicateRefusal(sessionId, text: text, client: client) { return refusal }
            let message = Outgoing(
                sessionId: sessionId, text: text, clientId: clientId, mentions: mentions, queue: queue, proof: proof)
            return await sendText(message, client: client)
        case .sendNow, .answerTrustPrompt, .submitLoginCode:
            // The terminal engine's "send now", trust card and typed sign-in code. Still read
            // from an older client, and refused with a code: nothing types into a pane.
            return [.error(Self.structuredUnavailable)]
        case .interrupt(let sessionId):
            if let refusal = terminalInterruptRefusal(sessionId) { return refusal }
            return await interruptSession(sessionId)
        case .retire(let sessionId):
            return await retire(sessionId)
        case .resumeSession(let sessionId, _):
            return await resumeInterrupted(sessionId)
        case .wakeSession(let sessionId, _):
            return await wakeSession(sessionId)
        case .listProjects:
            return [.projects(scanProjects())]
        case .openProject, .closeProject, .refreshProjectSummary, .requestIdeas, .acceptIdea, .dismissIdea, .dismissProposal,
             .sendThreadMessage, .openSupervisor, .closeSupervisor, .sendSupervisorMessage, .addSupervisorNote,
             .deleteSupervisorNote, .openSuggestions, .closeSuggestions, .dismissSuggestion, .snoozeSuggestion, .muteSuggestions,
             .runSuggestedUpdate, .openSoftwareUpdate,
             .openBoard, .closeBoard, .saveGoal, .setStep, .removeGoal, .followGoal, .actOnProposal, .dismissProposalRecord,
             .editNote, .confirmNote, .orderGoals, .reviseBrief, .openGrants, .giveGrant, .revokeGrants, .auditEntries,
             .openMemory, .closeMemory, .stopSupervisorTurn, .newSupervisorConversation, .supervisorHelping:
            guard let supervisor else { return [.error("supervisor not available")] }
            let replies = await supervisor.handle(message, client: client)
            return replies + configChangeStates(in: replies)
        case .recordProposalControl(let messageId, let projectPath, let proof, let requestId):
            let carried = ClaimedControl.Carried(proof: proof, requestId: requestId)
            return await runProposedControl(messageId, projectPath: projectPath, carrying: carried, client: client)
        case .sendProposedReply(let messageId, let projectPath, let text, let proof):
            return await runProposedReply(messageId, projectPath: projectPath, shownText: text, proof: proof, client: client)
        case .runHookTest(let messageId, let proof):
            guard let supervisor else { return [.error("supervisor not available")] }
            if let refusal = await hookTestRefusal(messageId, proof: proof, supervisor: supervisor, client: client) { return [refusal] }
            return await supervisor.runHookTest(messageId, with: await hookTestRunner(), client: client)
        case .fetchProjectLogo, .findProjectLogos, .setProjectLogo:
            return await handleLogos(message)
        case .scanLeftovers, .cleanUpLeftovers, .restoreCleanup, .purgeCleanup:
            return await handleHousekeeping(message)
        case .listProjectSources, .previewProjectSource, .browseDirectory, .addProjectSource, .removeProjectSource:
            return await handleSources(message)
        case .watchTimeline(let sessionId, let after):
            return await watchTimeline(sessionId: sessionId, after: after, client: client?.timelineClient)
        case .unwatchTimeline(let sessionId):
            return await unwatchTimeline(sessionId: sessionId, client: client?.timelineClient)

        case .beginLogin(let agent, let proof), .openSignInTerminal(let agent, let proof):
            if let refused = refuseSignIn(agent, proof: proof, client: client) { return refused }
            return await handleLifecycle(message)
        case .updateAgent(let agent, let facts, let proof):
            if let refused = refuseUpdate(agent, facts: facts, proof: proof, client: client) { return refused }
            return await handleLifecycle(message)
        case .listAgents, .listConversations, .setSessionModel, .restartSession, .resumeConversation, .cancelLogin:
            return await handleLifecycle(message)
        case .listMcpServers(let agent, let projectPath):
            return await listMcpServers(agent, projectPath)
        case .readFolderTrust(let agent, let projectPath):
            return await readFolderTrust(agent, projectPath)
        case .trustFolder(let agent, let projectPath, _):
            return await trustFolder(agent, projectPath)
        case .previewMcpChange(let agent, let projectPath, let change):
            return await previewMcpChange(agent, projectPath, change)
        case .confirmMcpChange(let token, _):
            return await confirmMcpChange(token)
        case .discardMcpChange(let token):
            return discardMcpChange(token)
        case .setMcpServersOff(let agent, let names, let off, _):
            return setMcpServersOff(agent, names, off: off)
        case .gitStatus(let target):
            return await gitStatus(target)
        case .previewGitAction(let target, let action):
            return await previewGitAction(target, action)
        case .confirmGitAction(let token):
            return await confirmGitAction(token)

        case .fileDiff(let sessionId, _, _):
            // The review asks for its first file's diff when it opens: a diff served to a
            // client means the user opened it.
            let replies = await handleReview(message)
            if case .fileDiff? = replies.first { noteReviewOpened(sessionId) }
            return replies
        case .listChanges, .readFile:
            return await handleReview(message)

        case .refreshUsage(let agent):
            return await refreshUsage(agent)
        case .watchHealth, .unwatchHealth:
            // Served per connection by `ControlServer` when the host has a `HealthMonitor`.
            return [.error(HealthWatch.unavailable)]
        case .watchPorts, .unwatchPorts, .authorizeForward:
            // Served by the control server's `PortWatcher`, per connection.
            return [.error("ports not available")]
        case .authorizeAttach(let window, _):
            // Presence was checked before this (`presenceStatement`): only the window is left.
            return [.attachAuthorized(window: window, allowed: await isAttachable(window))]

        case .listArtifacts, .pinArtifact, .unpinArtifact, .readArtifactChunk, .prepareArtifactDownload,
             .readDownloadChunk, .releaseArtifactDownload:
            // Downloads and rate limits are per connection; a caller without one shares one.
            return await handle(message, client: client?.id ?? ArtifactService.sharedClient)
        case .beginAttachment, .attachmentChunk, .endAttachment, .cancelAttachment:
            return await attachmentReplies(message, client: client?.id ?? ArtifactService.sharedClient)
        case .runCommand(_, let command, _, _) where command.isUnknown:
            // A newer client's command, or one with an argument this host cannot read.
            return [.error(Self.unsupportedCommand)]
        case .openInTerminal(let sessionId, let interrupt, let proof):
            return await openInTerminal(sessionId, interrupt: interrupt, proof: proof, client: client)
        case .returnFromTerminal(let sessionId, let proof):
            return await returnFromTerminal(sessionId, proof: proof, client: client)
        case .runCommand(let sessionId, let command, _, let requestId):
            return await runCommand(command, in: sessionId, requestId: requestId, client: client)
        case .setSessionMode(let sessionId, let mode, _):
            return await setSessionMode(mode, of: sessionId)
        case .searchFiles(let sessionId, let query, let requestId):
            return await searchFiles(query, in: sessionId, requestId: requestId, client: client?.id ?? ArtifactService.sharedClient)
        case .cancelInput(let sessionId, let clientId):
            return await cancelInput(clientId, in: sessionId)
        case .endLingeringSessions(let ids, _):
            return await endLingeringSessions(ids)
        case .retryLingeringCheck:
            return await retryLingeringCheck()
        case .skipLingeringCheck:
            return await skipLingeringCheck()
        case .applyConfigChange, .undoConfigChange:
            return await handleConfigChange(message)
        }
    }

    /// What runs a doctor's hook test: the engine's hook process runner, a new folder under
    /// the host's `HostPaths.hookTestsDir`, and the agents' environment as a session gets it.
    func hookTestRunner() async -> HookTestRunner {
        let parent = paths.hookTestsDir
        return HookTestRunner(
            runner: hookProcesses,
            makeDirectory: { try HookTestRunner.newFolder(in: parent) },
            environment: AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath()))
    }

    /// The answer to a structured-session message this engine cannot serve yet.
    static let structuredUnavailable = "not available"
    /// The answer to a `runCommand` whose command this host does not know.
    static let unsupportedCommand = "unsupported command"

    /// The decision is stored, so a failure to announce it is only logged: clients catch
    /// up from their next snapshot.
    func announceResolution(_ record: DecisionRecord) {
        do {
            try emit(.decisionResolved(record))
            try settle(sessionId: record.sessionId)
        } catch {
            log("host: announcing a decision failed (clients catch up on reconnect): \(error)")
        }
    }
}
