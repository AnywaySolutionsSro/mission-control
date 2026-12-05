import Foundation

/// The version of this wire protocol. A peer whose version is higher may send what this
/// one cannot read: the client then asks the user to update instead of reconnecting.
public enum ProtocolVersion {
    /// 2: `DecidedBy.phone`.
    /// 3: structured sessions (`SessionCatalog`, `SessionCommand`, `PermissionMode.plan`,
    /// `TimelineItem.Kind.notice`).
    public static let current = 3
}

public enum HostEvent: Codable, Sendable, Hashable {
    /// The host's state: sessions, pending decisions (oldest first), the latest resolved
    /// decisions (newest first) and the host's protocol version.
    case snapshot(
        sessions: [SessionInfo], pending: [DecisionRecord], resolved: [DecisionRecord] = [],
        protocolVersion: Int = ProtocolVersion.current
    )
    case sessionUpdated(SessionInfo)
    case sessionRemoved(id: String)
    case decisionCreated(DecisionRecord)
    case decisionResolved(DecisionRecord)
    /// The Claude subscription's 5-hour and 7-day limits changed (or a client just subscribed).
    case usage(SubscriptionUsage)
    /// A device the host had never seen connected through `mc-relay` (G5). An older client
    /// reads it as `.unknown`.
    case clientConnected(ClientDevice)
    /// An event from a newer host. Decoded so the stream goes on; skipped, never sent.
    case unknown
}

public enum ClientMessage: Codable, Sendable, Hashable {
    /// `protocolVersion` is `nil` from a client that predates it. `features`: the
    /// `ClientFeature` raw values the client announces; `nil` from a client that predates
    /// them (and the default, so a plain `hello` announces nothing).
    case hello(cursor: Int64?, protocolVersion: Int? = ProtocolVersion.current, features: [String]? = nil)
    /// `proof`: W4-SEC2 presence proof (`Presence.swift`), required by the host from a laptop
    /// for approving a request the rules escalated. `nil` from a client that predates it.
    /// `scope`, `form` and `switchMode` are `nil` from a client that predates them. `scope`:
    /// how far an allow reaches, honoured only when the record offers it. `form`: the values
    /// of `DecisionRecord.form`'s fields, by key. `switchMode`: the mode to continue in when
    /// approving a plan.
    case decide(
        id: UUID, verdict: Verdict, message: String?, proof: PresenceProof? = nil, scope: DecisionScope? = nil,
        form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil)
    /// Answers a pending question (`DecisionRecord.question`): one answer per question, or
    /// `nil` to skip it (Claude carries on without an answer). A host that predates it
    /// answers with an error.
    case answerQuestion(id: UUID, answers: [QuestionAnswer]?)
    /// `permissionMode` is `nil` from a client that predates it (the host reads that as
    /// `.rules`); a host that predates it ignores it. `agent` is `nil` from a client that
    /// predates it (the host starts Claude Code); a host refuses `.unknown`. `model` and
    /// `effort` are `nil` for the host's defaults (Settings); the host refuses values outside
    /// the agent's list. `isolation` nil means `.sameCheckout`. `origin` names the supervisor
    /// proposal it starts, if any: the host records the start and refuses a second one.
    /// `title` is the name the user gave it (`SessionInfo.title`), nil for none; the host
    /// refuses one it would not accept in `renameSession`, and a host that predates it
    /// ignores it.
    case startSession(
        projectPath: String, prompt: String?, permissionMode: PermissionMode? = nil, agent: AgentKind? = nil,
        model: String? = nil, effort: String? = nil, isolation: SessionIsolation? = nil,
        proof: PresenceProof? = nil, origin: StartOrigin? = nil, title: String? = nil)
    /// Names the session (`SessionInfo.title`, W4-NAME); nil or blank clears the name. The
    /// host answers an unknown session with "unknown session" and a name it refuses with an
    /// error, and otherwise with the session's `sessionUpdated`. A host that predates it
    /// skips the line.
    case renameSession(sessionId: String, title: String?)
    /// `clientId`, `mentions` and `queue` are `nil` from a client that predates them.
    /// `clientId`: the client's id for this message, which `inputState` and `cancelInput`
    /// name. `mentions`: what the text names with `@`. `queue`: true holds it for the next
    /// turn instead of handing it to the running one.
    /// `proof`: from a laptop, text that needs one (`TextPresence`) carries a proof of
    /// `PresenceStatement.message(sessionId:text:)`; nil otherwise, and from older clients.
    case sendText(
        sessionId: String, text: String, clientId: UUID? = nil, mentions: [Mention]? = nil, queue: Bool? = nil,
        proof: PresenceProof? = nil)
    /// The old engine's "Send now" (it typed into the session's terminal). No client sends it
    /// any more; the host still decodes it, so an older client gets a coded answer, and
    /// refuses it with `HostErrorCode.unavailable`.
    case sendNow(sessionId: String, text: String)
    case interrupt(sessionId: String)
    case retire(sessionId: String)
    /// Resumes an interrupted session's conversation with its original launch settings.
    /// Nothing is re-sent to the agent; a host that predates it answers with an error.
    /// From a laptop, a session whose mode lets its agent do more than `rules` needs a
    /// presence proof (`PresenceStatement.resume`).
    case resumeSession(sessionId: String, proof: PresenceProof? = nil)
    /// Starts the agent of a cold session on its conversation, from a laptop whose input the
    /// host refused with `presenceRequired` (the session's mode lets its agent do more than
    /// `rules`). Needs the same proof as `resumeSession` (`PresenceStatement.resume`). The
    /// client sends it once, then its input again. An older host answers "unsupported".
    case wakeSession(sessionId: String, proof: PresenceProof? = nil)
    case listProjects
    /// Starts streaming a session's conversation to this client: everything after the
    /// item `after` (all of it when nil), then each new or updated item as it happens.
    case watchTimeline(sessionId: String, after: String?)
    case unwatchTimeline(sessionId: String)
    /// Project page: subscribes this client to the project's supervisor state.
    case openProject(projectPath: String)
    case closeProject(projectPath: String)
    case refreshProjectSummary(projectPath: String)
    case requestIdeas(projectPath: String)
    /// Marks the idea accepted. The host answers with `newSessionDraft` for the idea's
    /// proposed prompt, unless `startsSession` is true: the client started the session
    /// itself and wants no draft. `nil` from a client that predates it.
    case acceptIdea(id: UUID, startsSession: Bool? = nil)
    case dismissIdea(id: UUID, reason: String?)
    /// Dismisses a thread's "Proposed session" card: the host records it like a start, so
    /// the proposal is never startable again; the message comes back with `started`
    /// marked dismissed. A host that predates it drops it.
    case dismissProposal(messageId: UUID, projectPath: String)
    case sendThreadMessage(projectPath: String, text: String, ideaId: UUID?)
    /// Saves a note for a listed project (`SupervisorNote`): the user's own words, from the
    /// page's notes list or a "Proposed note" card. The host cleans and bounds the text and
    /// answers nothing, or an error; every client on the page gets the new `projectState`.
    /// A host that predates it answers "unsupported message".
    /// From a laptop it needs a proof of `PresenceStatement.addNote` (`HostFeature.boundPresence`).
    case addSupervisorNote(projectPath: String, text: String, proof: PresenceProof? = nil)
    /// Deletes one of a listed project's notes; answered like `addSupervisorNote`. From a
    /// laptop it needs a proof of `PresenceStatement.deleteNote`.
    case deleteSupervisorNote(projectPath: String, id: UUID, proof: PresenceProof? = nil)
    // The Supervisor as a development assistant. A client sends these only to a host that
    // announces `HostFeature.supervisorAssistant` (`ClientMessage.requiredFeature`); a host
    // that predates them skips the line.
    /// Subscribes this client to the board: answered with `boardState` (and `goalUpdated` for
    /// a goal that did not fit it), then `goalUpdated` and `goalRemoved` as the board changes.
    case openBoard
    case closeBoard
    /// The user's own goal: a new one with no steps when no goal has its id, else a new title,
    /// status or "Follow" for that goal. A new title needs the goal's current `revision`.
    case saveGoal(Goal)
    /// The user's own mark on a step (`todo`, `done`, `skipped`).
    case setStep(id: UUID, status: ManualStatus)
    case removeGoal(id: UUID)
    case followGoal(id: UUID, on: Bool)
    /// The user's order of one project's goals (or of the goals of no project): at most
    /// `BoardLimits.orderedGoals` ids, each a goal of that same project, once.
    case orderGoals(ids: [UUID])
    /// A brief the user edited on the start sheet: brief `brief` of proposal record
    /// `proposalId`, as `revised`. The host checks it as it checks a proposed brief, stores it
    /// as the brief's next revision and answers with its draft (`StartOrigin.revision`).
    case reviseBrief(proposalId: UUID, brief: Int, revised: SessionBrief)
    /// Carries out a proposal record (`SupervisorProposal`) by its id: the host looks up what
    /// it proposed and checks it again against the current state first. `selection` names the
    /// rows of a batch to start (nil: all). `proof` is for a proposal that needs presence.
    case actOnProposal(id: UUID, selection: [Int]? = nil, proof: PresenceProof? = nil)
    /// Dismisses an open proposal record; it can never be carried out after that.
    case dismissProposalRecord(id: UUID)
    /// The user's new text for a saved note, project or global; it also confirms the note.
    /// From a laptop it needs a proof of `PresenceStatement.editNote`.
    case editNote(id: UUID, text: String, proof: PresenceProof? = nil)
    /// The user vouches for a saved note again ("check" in the memory view). From a laptop it
    /// needs a proof of `PresenceStatement.confirmNote`.
    case confirmNote(id: UUID, proof: PresenceProof? = nil)
    /// Subscribes this client to every note (the memory view): answered with `memoryNotes`,
    /// sent again after every change of any note. Sent only to a host that announces
    /// `HostFeature.memoryView`.
    case openMemory
    case closeMemory
    /// Session lifecycle (Lifecycle.swift). The host answers with `agentInventory`.
    case listAgents
    /// The host answers with `conversations` for this (scanned) project.
    case listConversations(projectPath: String)
    /// Changes an idle session's model and/or effort for this session only.
    case setSessionModel(sessionId: String, model: String?, effort: String?)
    /// Restarts an idle session, keeping its conversation.
    case restartSession(sessionId: String)
    /// Starts a session that continues a saved conversation of this project.
    case resumeConversation(
        projectPath: String, agent: AgentKind, conversationId: String,
        permissionMode: PermissionMode? = nil, model: String? = nil, effort: String? = nil,
        proof: PresenceProof? = nil)
    /// Signs the host's agent in again; the host answers with `loginPrompt`.
    /// From a laptop it needs a presence proof (`PresenceStatement.signIn`), for either agent.
    case beginLogin(agent: AgentKind, proof: PresenceProof? = nil)
    /// The old engine's sign-in code, which it typed into a terminal. No client sends it any
    /// more; the host still decodes it and refuses it with `HostErrorCode.unavailable`.
    case submitLoginCode(agent: AgentKind, code: String)
    case cancelLogin(agent: AgentKind)
    /// Opens the agent's sign-in in a terminal window on the Studio (Claude only); the host
    /// answers `signInTerminal` with the window to show. Sent only to a host that announces
    /// `HostFeature.signInTerminal`.
    /// From a laptop it needs a presence proof (`PresenceStatement.signIn`).
    case openSignInTerminal(agent: AgentKind, proof: PresenceProof? = nil)
    /// Updates the agent's CLI and restarts its idle sessions on the new version. From a
    /// suggestion card, `facts` is the item's facts (`"0.172.1->0.172.3"`): the host reads the
    /// inventory again first and refuses unless it still offers exactly that update, inside the
    /// supported Codex minor. Absent from Settings and from older clients. From a laptop it
    /// needs a presence proof (`PresenceStatement.updateAgent`), bound to `facts` too.
    case updateAgent(agent: AgentKind, facts: String? = nil, proof: PresenceProof? = nil)
    /// A cheap liveness check; the host answers `pong` with the same nonce. Sent only to a
    /// host whose snapshot lists `HostFeature.ping` (an older host drops unknown messages).
    case ping(nonce: Int64)
    /// Written by `mc-relay` before any byte from the client: who is on the other end of
    /// this connection. The host honours it only as a connection's first line, so a client
    /// behind the relay can never claim another identity.
    /// `presenceKey`: the presence key its `authorized_keys` line names (`PresenceKeyText`),
    /// nil for a line without one.
    case relayHello(address: String, keyFingerprint: String?, presenceKey: String? = nil)
    /// Git panel: the host answers with `gitInfo`.
    case gitStatus(target: GitTarget)
    /// Step one of a writing git action: the host answers with `gitActionPreview`.
    case previewGitAction(target: GitTarget, action: GitAction)
    /// Step two: runs exactly what the preview showed, once, before the token expires.
    case confirmGitAction(token: UUID)
    /// Review (`Review.swift`): the session's changed files against `base` (`changes`).
    case listChanges(sessionId: String, base: ReviewBase)
    /// One changed file's hunks (`fileDiff`).
    case fileDiff(sessionId: String, path: String, base: ReviewBase)
    /// A text file under the session's directory, from line `startLine` (1-based) (`fileChunk`).
    case readFile(sessionId: String, path: String, startLine: Int)
    /// Dashboard: the host sends `health` now and every 10 s until `unwatchHealth` or the
    /// connection closes.
    case watchHealth
    case unwatchHealth
    /// Reads `agent`'s usage windows now, on the user's click: the host starts the agent
    /// briefly (for Claude this runs the user's SessionStart hooks) and answers with
    /// `agentUsage`, or an error. At most once a minute per agent. Needs `HostFeature.agentUsage`.
    case refreshUsage(agent: AgentKind)
    /// Ports: reports the session's listening ports to this client (`ports`) now and
    /// whenever they change, until `unwatchPorts` or the connection ends.
    case watchPorts(sessionId: String)
    case unwatchPorts(sessionId: String)
    // Artifacts (see Artifacts.swift).
    case listArtifacts(sessionId: String)
    case pinArtifact(sessionId: String, relativePath: String)
    case unpinArtifact(sessionId: String, relativePath: String)
    /// `length` is at most `ArtifactLimits.maxChunkBytes`.
    case readArtifactChunk(sessionId: String, artifactId: String, offset: Int64, length: Int)
    /// Packs a bundle or directory artifact; answered with `artifactPrepared`.
    case prepareArtifactDownload(sessionId: String, artifactId: String)
    case readDownloadChunk(downloadId: UUID, offset: Int64, length: Int)
    case releaseArtifactDownload(downloadId: UUID)
    /// Sent by `mc-relay` in forward mode before it connects to a Studio port: may this
    /// connection reach `port`? The host answers `forwardAuthorized`. An allowed forward
    /// holds one of the host's `PortWatcher.maxForwards` leases until this connection ends.
    case authorizeForward(port: Int)
    /// Sent by `mc-relay` before it attaches to the Studio terminal window `window`: may this
    /// connection type into it? Needs a proof of `PresenceStatement.attach` from a laptop; the
    /// host answers `attachAuthorized`, allowing only a window it opened itself (a session's
    /// hand-off window, or a sign-in window while open).
    case authorizeAttach(window: String, proof: PresenceProof? = nil)
    /// The supervisor panel (every area): subscribes this client to the thread that belongs
    /// to no project; the host answers with `supervisorThread` and the budget.
    case openSupervisor
    case closeSupervisor
    /// A message to that thread with what the user is looking at, if they kept it attached.
    case sendSupervisorMessage(text: String, context: SupervisorContext?)
    /// Stops the Supervisor's turn in flight in `thread` (a project's path, or
    /// `ThreadMessage.globalThread` for the panel), if one runs: its text so far is dropped
    /// and nothing else changes. A client sends it only to a host that announces
    /// `HostFeature.supervisorStreaming`; with nothing running it does nothing.
    case stopSupervisorTurn(thread: String)
    /// Starts a new conversation in `thread`: the messages so far stay stored but are no
    /// longer shown or sent with the next turn. Refused while the Supervisor answers there
    /// (a wake gives way). Only to a host that announces `HostFeature.supervisorStreaming`.
    case newSupervisorConversation(thread: String)
    /// The "Run test and continue" button of a doctor's hook test card (`ThreadAction.hookTest`):
    /// the host looks the test up by its message, runs it once if the config still has that
    /// command, posts the result to the thread and lets the diagnosis continue. From a laptop
    /// it needs a presence proof (`PresenceStatement.hookTest`). A host that predates it drops it.
    case runHookTest(messageId: UUID, proof: PresenceProof? = nil)
    /// The button of a session control card (`ThreadAction.sessionControl`) was pressed. A host
    /// that announces `HostFeature.runsProposedControls` claims the message once (its `started`,
    /// so the card reads "Sent" on every client and after a relaunch) and runs the control the
    /// host stored with it, through the same checks as the control's own request; a second
    /// claim is refused and runs nothing. `projectPath` is the message's thread
    /// (`ThreadMessage.globalThread` for the panel). A client sends it only to such a host.
    /// `proof` signs the statement the control's own request needs (as `runCommand`'s does);
    /// the host checks it against that request. `requestId` is the one the control's own
    /// `runCommand` would carry (a stop), echoed in its `commandOutput`.
    case recordProposalControl(messageId: UUID, projectPath: String, proof: PresenceProof? = nil, requestId: UUID? = nil)
    // Composer attachments (see Attachments.swift). Each step is answered with
    // `attachmentProgress`, the last with `attachmentStored`, any refusal with `attachmentError`.
    /// Starts an upload into the session's folder: the file's name (only a sanitized part is
    /// kept), its size and the SHA-256 (lowercase hex) of all its bytes.
    case beginAttachment(uploadId: UUID, sessionId: String, name: String, sizeBytes: Int64, sha256: String)
    /// The upload's chunk `index` (0, 1, 2, … in order), at most `AttachmentLimits.chunkBytes`.
    case attachmentChunk(uploadId: UUID, index: Int, data: Data)
    case endAttachment(uploadId: UUID)
    /// Drops an unfinished upload; answered with nothing.
    case cancelAttachment(uploadId: UUID)
    /// The old engine's answer to a folder-trust dialog in a session's terminal. No client
    /// sends it any more; the host still decodes it and refuses it with
    /// `HostErrorCode.unavailable`.
    case answerTrustPrompt(sessionId: String, trust: Bool, proof: PresenceProof? = nil)
    /// Project logos (`ProjectLogos.swift`). The host answers with `projectLogo`.
    case fetchProjectLogo(projectPath: String)
    /// Searches the project's repository for images that could be its logo; answered with
    /// `projectLogoCandidates`. Sets nothing.
    case findProjectLogos(projectPath: String)
    /// Sets the project's logo from a repository image (`candidatePath`, relative to the
    /// project) or from `image` (PNG or JPEG bytes the user picked); neither clears it. The
    /// host validates and rasterizes either, then sends every client the projects again.
    case setProjectLogo(projectPath: String, candidatePath: String? = nil, image: Data? = nil)
    /// Housekeeping (`Housekeeping.swift`): the host scans its disk for AI leftovers now
    /// and answers with `housekeeping`.
    case scanLeftovers
    /// Removes the leftovers with these `HousekeepingItem.id`s: the user's confirmation. The
    /// host scans again and removes only those its own rules still call safe; answered with
    /// `housekeepingResult`, then `housekeeping`.
    case cleanUpLeftovers(ids: [String])
    /// Puts the item of the cleanup log's record `id` back from the Trash to where it was
    /// (Recent cleanups' Restore): never over anything, never through a link, never while a
    /// session works there. Answered with `housekeeping` to every client, or an error that
    /// says why not.
    case restoreCleanup(id: UUID)
    /// Deletes the item of the cleanup log's record `id` from the Trash for good, and nothing
    /// else there. From a laptop it needs a presence proof (`PresenceStatement.purgeCleanup`).
    /// Answered with `housekeeping` to every client, or an error that says why not.
    case purgeCleanup(id: UUID, proof: PresenceProof? = nil)
    // Project sources (`ProjectSources.swift`, W4-ROOTS). A host that predates them drops
    // these. Every change is answered with `projectSources` and `projects` to every client.
    /// The host answers with `projectSources`.
    case listProjectSources
    /// What adding `path` would do; answered with `projectSourcePreview`. Changes nothing.
    /// `kind` nil lets the host detect it; `depth` nil is 1.
    case previewProjectSource(path: String, kind: ProjectSourceKind? = nil, depth: Int? = nil)
    /// The child directory names of `path`, for the add flow's autocomplete; answered with
    /// `directoryListing`.
    case browseDirectory(path: String)
    /// Adds a source. From a laptop it needs a presence proof (`PresenceStatement.addSource`).
    /// `confirmHome` is the user's yes to adding the home folder itself.
    case addProjectSource(
        path: String, kind: ProjectSourceKind? = nil, depth: Int? = nil, confirmHome: Bool? = nil,
        proof: PresenceProof? = nil)
    /// Removes a source; from a laptop it needs a presence proof too.
    case removeProjectSource(path: String, proof: PresenceProof? = nil)
    // Structured sessions (protocol version 3). A host that predates them skips these lines.
    /// Runs a native command on the session's agent; answered with `commandOutput` or an
    /// error. From a laptop, the commands the host names sensitive need a presence proof.
    /// `requestId` (nil from a client that predates it) comes back on its `commandOutput`.
    case runCommand(sessionId: String, command: SessionCommand, proof: PresenceProof? = nil, requestId: UUID? = nil)
    /// Switches the session's permission mode; answered with its `sessionUpdated`. From a
    /// laptop, switching to `bypass` needs a presence proof.
    case setSessionMode(sessionId: String, mode: PermissionMode, proof: PresenceProof? = nil)
    /// The agent's own file search, for the `@` picker; answered with `fileMatches` naming
    /// the same `requestId`.
    case searchFiles(sessionId: String, query: String, requestId: UUID)
    /// Hands the conversation to the agent's TUI in a terminal. Refused while a turn runs
    /// unless `interrupt` is true (the user confirmed). From a laptop it needs a presence proof.
    case openInTerminal(sessionId: String, interrupt: Bool, proof: PresenceProof? = nil)
    /// Ends the terminal hand-off: the host closes the terminal and drives the conversation again.
    /// From a laptop it needs a presence proof while the terminal's agent still runs: the
    /// return ends it. Sent without one first; the host answers `presenceRequired` when it
    /// needs one.
    case returnFromTerminal(sessionId: String, proof: PresenceProof? = nil)
    /// Takes back a message the agent has not taken yet (`InputState.queued`).
    case cancelInput(sessionId: String, clientId: UUID)
    /// Ends the lingering sessions with these `LingeringSession.id`s: the user's click on End
    /// or End all. The host looks each up again and ends only what is still the same
    /// process; answered with `lingeringSessions` to every client, or an error that says why
    /// one was not ended. Sent only to a host that listed them. From a laptop it needs a
    /// presence proof for exactly these ids (`PresenceStatement.endLingering`): it ends
    /// running processes.
    case endLingeringSessions(ids: [String], proof: PresenceProof? = nil)
    /// The banner's Retry while the host cannot check for terminal sessions from before the
    /// update: it lists again now; answered with `lingeringCheckFailed` and the list.
    case retryLingeringCheck
    /// The banner's "Continue without checking": the host resumes conversations without
    /// knowing whether an old terminal runs them. From a laptop it needs a presence proof
    /// (`PresenceStatement.skipLingeringCheck`).
    case skipLingeringCheck(proof: PresenceProof? = nil)
    // The supervisor's suggestions feed (spec §17.3, §17.4). Nothing here acts by itself:
    // each is the user's click.
    /// Subscribes this client to the whole feed (Home); answered with `suggestions`, and
    /// sent again whenever the feed or the mutes change.
    case openSuggestions
    case closeSuggestions
    /// Hides an item until its facts change (an idea: dismisses the idea).
    case dismissSuggestion(id: String)
    /// Hides an item for `days`, which must be 1 or 7.
    case snoozeSuggestion(id: String, days: Int)
    /// "Don't suggest this again" for one subject of `kind`, or (nil) the whole kind; `muted`
    /// false undoes it.
    case muteSuggestions(kind: Suggestion.Kind, subject: String?, muted: Bool)
    /// Runs the one fixed update of an outdated-package item, after the host checked its
    /// versions again (answered and followed by `updateProgress`). `facts` are the item's
    /// facts as the card showed them: nothing runs unless they are still the stored and the
    /// freshly checked ones. From a laptop it needs a presence proof over the id and facts.
    case runSuggestedUpdate(id: String, facts: String, proof: PresenceProof? = nil)
    /// Opens Software Update on the Studio; nothing is installed. From a laptop it needs a
    /// presence proof.
    case openSoftwareUpdate(proof: PresenceProof? = nil)
    /// Applies the config change of the doctor's message `messageId` (`ThreadAction.configChange`)
    /// as the host stored it. From a laptop it needs a presence proof. A host that predates it
    /// answers with an error.
    case applyConfigChange(messageId: UUID, proof: PresenceProof? = nil)
    /// Restores the backup of an applied config change, where the file is still as the change
    /// wrote it. From a laptop it needs a presence proof.
    case undoConfigChange(messageId: UUID, proof: PresenceProof? = nil)
    // Standing grants (assistant spec §7). A client sends these only to a host that announces
    // `HostFeature.grants`.
    /// Subscribes this client to the live grants: answered with `grants`, sent again on every
    /// change, to every client that opened them.
    case openGrants
    /// The user gives a grant. The host refuses it while `SupervisorConfig.grantsEnabled` is off,
    /// and from a laptop without a presence proof of exactly this draft
    /// (`PresenceStatement.giveGrant`).
    case giveGrant(draft: GrantDraft, proof: PresenceProof? = nil)
    /// Revokes the grant `id`, or every grant when nil. `interruptSessions` also interrupts the
    /// working sessions the revoked grants may control or message; without it no session ends.
    case revokeGrants(id: UUID?, interruptSessions: Bool = false)
    /// The grants' audit trail, newest first: answered with `auditEntries`.
    case auditEntries
    /// Settings › Supervisor › "Is it helping?": answered with `supervisorHelping`. Needs
    /// `HostFeature.supervisorHelping`.
    case supervisorHelping
    /// "Send to session" on a proposed message (`ThreadAction.replyToSession`) of `projectPath`'s
    /// thread: the host claims the message once, across clients and against a standing grant,
    /// and sends its stored text only when it is exactly `text`, the text the card showed. A
    /// second send is refused ("that message was already sent"). Needs `HostFeature.grants`; to
    /// an older host the client sends `sendText` as before. `proof`: from a laptop, text that
    /// needs one (`TextPresence`) carries a proof of `PresenceStatement.message(sessionId:text:)`
    /// for the session the card names, as a typed message would.
    case sendProposedReply(messageId: UUID, projectPath: String, text: String, proof: PresenceProof? = nil)

    // MCP servers (`HostFeature.mcpServers`). A client sends none of them to a host without it.
    /// The servers `agent` has for project `projectPath` (all its scopes merged), or the
    /// user's own when nil: answered with `mcpServers`.
    case listMcpServers(agent: AgentKind, projectPath: String?)
    /// What `change` would run, with every secret masked: answered with `mcpChangePreview`
    /// and its single-use token. Nothing runs yet.
    case previewMcpChange(agent: AgentKind, projectPath: String?, change: McpChange)
    /// Runs the previewed change `token` names: answered with `mcpChangeResult`, then a fresh
    /// `mcpServers`. From a laptop it needs a proof for exactly that preview
    /// (`PresenceStatement.mcpChange`).
    case confirmMcpChange(token: UUID, proof: PresenceProof? = nil)
    /// The user cancelled the preview `token`: the host forgets it (and the secrets it holds).
    case discardMcpChange(token: UUID)
    /// Turns `names` of `agent` off in Octopod (`off`), or back on (`HostFeature.mcpUseInOctopod`):
    /// kept in Octopod's own config, sent to every client as `mcpServersOff`, and applied to
    /// every running session of the agent at once. From a laptop it needs a proof of
    /// `PresenceStatement.mcpUse` for exactly these names.
    case setMcpServersOff(agent: AgentKind, names: [String], off: Bool, proof: PresenceProof? = nil)

    // Folder trust (`HostFeature.folderTrust`). A client sends neither to a host without it.
    /// Whether `agent` (Codex) trusts listed project `projectPath`, read from the agent
    /// itself: answered with `folderTrust`. Nothing is written.
    case readFolderTrust(agent: AgentKind, projectPath: String)
    /// **Trust this folder in Codex**: asks the agent itself to record that it trusts listed
    /// project `projectPath`, then reads the trust again: answered with `folderTrust`. From a
    /// laptop it needs a proof for exactly that agent and folder
    /// (`PresenceStatement.trustFolder`).
    case trustFolder(agent: AgentKind, projectPath: String, proof: PresenceProof? = nil)
}

public enum ServerMessage: Codable, Sendable, Hashable {
    case event(seq: Int64, HostEvent)
    /// A decision as the host holds it now, to the client whose `decide` (or
    /// `answerQuestion`) it answers: still pending after a refusal, so its card comes back,
    /// or resolved before this client's verdict arrived. Never a numbered event: the client
    /// applies it whatever its last seq and does not move that seq. An older client skips
    /// the line.
    case decisionState(DecisionRecord)
    case projects([ProjectInfo])
    /// A refusal or failure as bare text: to a client that did not announce
    /// `ClientFeature.structuredErrors`, and from a host that predates it.
    case error(String)
    /// A refusal or failure with its subject and code (`HostError`), to a client that
    /// announced `ClientFeature.structuredErrors` only.
    case failure(HostError)
    /// Conversation items for a watched session. `reset` replaces what the client holds
    /// (first answer to a watch, or the transcript was rewritten); otherwise items are
    /// appended, or replace an earlier item with the same id.
    case timeline(sessionId: String, items: [TimelineItem], reset: Bool)
    /// More text at the end of an item the client holds (spec §8a.7, R25): `text` goes after
    /// the first `offset` Unicode scalars of the item's text. Only to a client that announced
    /// `ClientFeature.timelineAppend`; an older client gets the whole item in `timeline`. A
    /// client whose item is not `offset` scalars long asks for the item again.
    case timelineAppend(sessionId: String, itemId: String, offset: Int, text: String)
    /// One piece of a line longer than `LineParts.splitAbove`, to a client that announced
    /// `ClientFeature.lineParts`: the pieces of one `id`, `index` 0, 1, … in order, joined,
    /// are that line. Lines of other lanes may come between them (`LineParts`).
    case linePart(id: UUID, index: Int, last: Bool, text: String)
    /// The whole supervisor state of an opened project (on open, and after big changes).
    case projectState(ProjectSupervisorState)
    case ideaUpdated(SupervisorIdea)
    case threadMessage(ThreadMessage)
    /// More text of the reply `messageId` being drafted in `thread` (a project's path, or
    /// `ThreadMessage.globalThread`): `text` goes after the first `offset` Unicode scalars of
    /// the draft. Offset 0 starts the draft again. A client whose draft is not `offset`
    /// scalars long waits for the whole message (`threadMessage`, same id). Only to a client
    /// that announced `ClientFeature.threadDeltas`.
    case threadDelta(thread: String, messageId: UUID, offset: Int, text: String)
    /// What the Supervisor does while it drafts `messageId` (`ThreadActivity`). Only to a
    /// client that announced `ClientFeature.threadDeltas`.
    case threadActivity(thread: String, messageId: UUID, activity: ThreadActivity)
    case projectSummary(ProjectSummary)
    case supervisorBudget(SupervisorBudget)
    /// Opens the New Session flow prefilled (accepted idea); the user still presses Return.
    /// With `brief` and `origin` (a session brief acted on, `actOnProposal`), the start sheet
    /// takes the brief's title, workflow, agent, model, effort, mode and isolation, and its
    /// `startSession` carries `origin`. Both are absent from a host that predates them.
    case newSessionDraft(projectPath: String, prompt: String, brief: SessionBrief? = nil, origin: StartOrigin? = nil)
    /// Which agents are installed and usable (on subscribe, on `listAgents` and on change).
    case agentInventory([AgentStatus])
    /// Resumable conversations of a project, newest first.
    case conversations(projectPath: String, items: [ConversationSummary])
    case sessionLifecycle(SessionLifecycleState)
    /// Open `url` in a browser and enter `userCode` there when there is one.
    case loginPrompt(agent: AgentKind, url: String, userCode: String?, expiresAt: Date?)
    case loginCompleted(agent: AgentKind)
    case loginFailed(agent: AgentKind, reason: String)
    /// The agent's sign-in runs in the tmux window `window` on the Studio; the client shows it
    /// (`openSignInTerminal`'s answer). The window's name is `login-<agent>`.
    case signInTerminal(agent: AgentKind, window: String)
    case agentUpdate(agent: AgentKind, phase: AgentUpdatePhase, message: String?)
    /// The answer to `ClientMessage.ping`.
    case pong(nonce: Int64)
    case gitInfo(GitInfo)
    case gitActionPreview(GitActionPreview)
    case gitActionResult(GitActionResult)
    /// Review answers (`Review.swift`), to the requesting client only.
    case changes(ChangeList)
    case fileDiff(FileDiff)
    case fileChunk(FileChunk)
    /// A sample of the Studio's health, for a client that watches it.
    case health(StudioHealth)
    /// Each agent's subscription windows (`AgentUsage`), the full set each time: on subscribe
    /// and when one changes. Only to a client that announced `ClientFeature.agentUsage`, from a
    /// host that announces `HostFeature.agentUsage`.
    case agentUsage([AgentUsage])
    /// Ports: every port a watched session listens on (empty once it has none or ended).
    case ports(sessionId: String, ports: [SessionPort])
    // Artifacts (see Artifacts.swift).
    case artifacts(sessionId: String, items: [ArtifactInfo])
    /// `id` is the artifact id, or the download id's `uuidString` for a prepared download.
    case artifactChunk(id: String, offset: Int64, data: Data, eof: Bool)
    case artifactPrepared(PreparedDownload)
    case artifactError(id: String, code: ArtifactErrorCode, message: String)
    /// The answer to `authorizeForward`: where a live session listens on `port` (connect to
    /// `address.forwardTarget`), or nil when the port may not be reached.
    case forwardAuthorized(port: Int, address: ListenAddress?)
    /// The answer to `authorizeAttach`: whether `mc-relay` may attach to `window`.
    case attachAuthorized(window: String, allowed: Bool)
    /// R1-auth: the sign-in pages a session watched for its ports shows, each waiting on a
    /// localhost callback the session listens on (empty once there are none). SignIn.swift.
    case signInLinks(sessionId: String, links: [SignInLink])
    /// The global thread, oldest first, replacing what the client holds (on `openSupervisor`).
    /// Its new messages come as `threadMessage` with `ThreadMessage.globalThread` as project.
    case supervisorThread([ThreadMessage])
    // Composer attachments, to the uploading client only.
    /// The host has `receivedBytes` of the upload (0 after `beginAttachment`).
    case attachmentProgress(uploadId: UUID, receivedBytes: Int64)
    case attachmentStored(AttachmentStored)
    case attachmentError(uploadId: UUID, code: AttachmentErrorCode, message: String)
    /// The answer to `fetchProjectLogo`.
    case projectLogo(ProjectLogo)
    /// The answer to `findProjectLogos`, best match first.
    case projectLogoCandidates(projectPath: String, items: [ProjectLogoCandidate])
    /// The host's latest scan for AI leftovers (after a scan, to every client).
    case housekeeping(HousekeepingReport)
    /// What a clean-up removed and what it left alone.
    case housekeepingResult(HousekeepingResult)
    /// The configured project sources as last scanned (on `listProjectSources`, and to
    /// every client after a change).
    case projectSources([ProjectSourceStatus])
    case projectSourcePreview(ProjectSourcePreview)
    case directoryListing(DirectoryListing)
    // Structured sessions (protocol version 3). An older client skips these lines.
    /// What a session offers (commands, agents, models, modes, MCP servers): to every client,
    /// when the session's agent is ready and whenever the catalog changes.
    case sessionCatalog(SessionCatalog)
    /// The answer to `searchFiles`, best match first.
    case fileMatches(sessionId: String, requestId: UUID, items: [FileMatch])
    /// The answer to `runCommand`, to the requesting client only, with the request's
    /// `requestId` (nil when it had none, and from a host that predates it).
    case commandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput, requestId: UUID? = nil)
    /// What became of the message a client sent with this `clientId`.
    case inputState(sessionId: String, clientId: UUID, state: InputState)
    /// The agents that still run on the Studio and that Octopod does not drive
    /// (`LingeringSession`): to a client after its snapshot when there are any, and to every
    /// client when the list changes. An empty list means there are none.
    case lingeringSessions([LingeringSession])
    /// True while the host's listing of terminal sessions from before the update has failed
    /// again and again and no conversation is resumed: the banner offers Retry and "Continue
    /// without checking". Sent after the snapshot while true, and to every client on a change.
    case lingeringCheckFailed(Bool)
    // The Supervisor as a development assistant (`HostFeature.supervisorAssistant`). An older
    // client skips these lines.
    /// The board, open goals first, to a client that opened it. Goals that do not fit the
    /// line's budget (`BoardWire.maxStateBytes`) follow as `goalUpdated`.
    case boardState([GoalWithSteps])
    case goalUpdated(GoalWithSteps)
    case goalRemoved(UUID)
    /// The order of goals the user set (`orderGoals`), to the board's clients.
    case goalsOrdered([UUID])
    /// A proposal record, when its message is shown and whenever its state changes.
    case proposalUpdated(SupervisorProposal)
    /// The global notes, to the panel's clients (on `openSupervisor` when there are any, and
    /// after every change).
    case globalNotes([SupervisorNote])
    /// Every note, global first, then each listed project's, to the memory view's clients (on
    /// `openMemory` and after every change). `more` counts the notes left out to keep the line
    /// within `MemoryWire.maxBytes`.
    case memoryNotes(notes: [SupervisorNote], more: Int)
    /// What became of the config change of message `messageId`: after an apply or an undo,
    /// and with the global thread for every change applied before.
    case configChangeState(messageId: UUID, state: ConfigChangeState)
    /// The whole suggestions feed (urgent first, at most 50, `more` counts the rest) and the
    /// mutes, on `openSuggestions` and whenever either changes.
    case suggestions(items: [Suggestion], more: Int, mutes: [SuggestionMute])
    /// An update started with `runSuggestedUpdate`: its state and the last of its log (at
    /// most 64 KiB, sanitized).
    case updateProgress(id: String, state: UpdateState, logTail: String)
    /// Whether grants are switched on, the live grants and the sessions started under a grant
    /// (`HostFeature.grants`): to a client that opened them, and again on every change.
    case grants(GrantsState)
    /// The answer to `ClientMessage.auditEntries`: given, used, revoked and expired, newest first.
    case auditEntries([GrantActivity])
    /// The answer to `ClientMessage.supervisorHelping`: the last seven days' counts.
    case supervisorHelping(HelpingReport)
    /// An agent's MCP servers for a project, or the user's own (`HostFeature.mcpServers`).
    case mcpServers(McpServerList)
    /// What a change would run (`previewMcpChange`).
    case mcpChangePreview(McpChangePreview)
    /// What a confirmed change came to (`confirmMcpChange`).
    case mcpChangeResult(McpChangeResult)
    /// The servers turned off in Octopod for one agent (`HostFeature.mcpUseInOctopod`): after the
    /// snapshot, and to every client on every change.
    case mcpServersOff(McpServersOff)
    /// The answer to `readFolderTrust` and `trustFolder` (`HostFeature.folderTrust`).
    case folderTrust(FolderTrust)
    /// The answer to a `startSession` or `resumeConversation` whose agent started
    /// (`HostFeature.startOutcomes`), to the client that asked: the session to open. A start
    /// that failed is answered with a `failure` that carries its `reason` instead.
    case sessionStarted(sessionId: String, projectPath: String)
}

/// One "Don't suggest this again": a subject of `kind`, or (nil) the whole kind.
public struct SuggestionMute: Codable, Sendable, Hashable {
    public let kind: Suggestion.Kind
    public let subject: String?

    public init(kind: Suggestion.Kind, subject: String?) {
        self.kind = kind
        self.subject = subject
    }
}

/// Where an update of a suggested package stands (spec §17.4).
public enum UpdateState: Codable, Sendable, Hashable {
    case running
    case succeeded
    /// The command exited with `status` (124: stopped after the time limit).
    case failed(status: Int32)
    /// Nothing ran, for the reason given (the versions changed, another update runs, …).
    case refused(String)
}

// MARK: - HostEvent coding

/// The same shape Swift synthesises (`{"<case>":{<labels or _0>}}`), written by hand so a
/// newer host's extra snapshot fields default and its unknown events decode as `.unknown`.
extension HostEvent {
    private enum Case: String, CodingKey {
        case snapshot, sessionUpdated, sessionRemoved, decisionCreated, decisionResolved, usage, clientConnected
    }

    private enum Fields: String, CodingKey {
        case sessions, pending, resolved, protocolVersion, features, id
        case value = "_0"
    }

    public init(from decoder: any Decoder) throws {
        // Every key, known or not: a keyed container would hide the unknown ones.
        let keys = try decoder.singleValueContainer().decode([String: JSONValue].self).keys
        guard keys.count == 1, let key = keys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "expected one event"))
        }
        guard let kind = Case(rawValue: key) else {
            self = .unknown
            return
        }
        let fields = try decoder.container(keyedBy: Case.self).nestedContainer(keyedBy: Fields.self, forKey: kind)
        switch kind {
        case .snapshot:
            self = .snapshot(
                sessions: try fields.decode([SessionInfo].self, forKey: .sessions),
                pending: try fields.decode([DecisionRecord].self, forKey: .pending),
                resolved: try fields.decodeIfPresent([DecisionRecord].self, forKey: .resolved) ?? [],
                protocolVersion: try fields.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? ProtocolVersion.current
            )
        case .sessionUpdated: self = .sessionUpdated(try fields.decode(SessionInfo.self, forKey: .value))
        case .sessionRemoved: self = .sessionRemoved(id: try fields.decode(String.self, forKey: .id))
        case .decisionCreated: self = .decisionCreated(try fields.decode(DecisionRecord.self, forKey: .value))
        case .decisionResolved: self = .decisionResolved(try fields.decode(DecisionRecord.self, forKey: .value))
        case .usage: self = .usage(try fields.decode(SubscriptionUsage.self, forKey: .value))
        case .clientConnected: self = .clientConnected(try fields.decode(ClientDevice.self, forKey: .value))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Case.self)
        switch self {
        case .snapshot(let sessions, let pending, let resolved, let version):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .snapshot)
            try fields.encode(sessions, forKey: .sessions)
            try fields.encode(pending, forKey: .pending)
            try fields.encode(resolved, forKey: .resolved)
            try fields.encode(version, forKey: .protocolVersion)
            try fields.encode(HostFeature.current.map(\.rawValue).sorted(), forKey: .features)
        case .sessionUpdated(let session):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .sessionUpdated)
            try fields.encode(session, forKey: .value)
        case .sessionRemoved(let id):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .sessionRemoved)
            try fields.encode(id, forKey: .id)
        case .decisionCreated(let record):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .decisionCreated)
            try fields.encode(record, forKey: .value)
        case .decisionResolved(let record):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .decisionResolved)
            try fields.encode(record, forKey: .value)
        case .usage(let usage):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .usage)
            try fields.encode(usage, forKey: .value)
        case .clientConnected(let device):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .clientConnected)
            try fields.encode(device, forKey: .value)
        case .unknown:
            throw EncodingError.invalidValue(
                self, .init(codingPath: encoder.codingPath, debugDescription: "unknown events are never sent"))
        }
    }
}
