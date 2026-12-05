import Foundation
import MCCore
import MCProtocol

/// Host-side proof of presence (W4-SEC2, R1 cross-cutting): which client messages are
/// sensitive, and the check `handle` makes before applying one.
extension HostEngine {
    /// The statement `message` must be proven for, or nil when it needs no proof: approving
    /// a pending request the rules escalated (not one merely "not covered"), starting or
    /// resuming a session that accepts edits or runs everything without asking, starting any
    /// brief of a supervisor proposal (bound to its stored content), trusting
    /// a folder, adding or removing a project source, a session command the agent's own table
    /// says needs presence (`commandNeedsPresence`, asked here before any command runs), a
    /// mode switch that is not to a narrower mode (`modeStatement`), deleting a cleanup's
    /// item from the Trash for good, running a suggested update and opening Software Update
    /// on the Studio (spec §17.4), ending agents that run without Octopod, applying or
    /// undoing a doctor's config change, giving a standing grant, carrying out a proposed
    /// plan, note or note retirement (bound to the stored action), running a previewed MCP
    /// server change (bound to its commands), a start whose prompt needs a proof as a laptop's
    /// message would (`TextPresence`, bound to the prompt, the agent and the mode), turning MCP
    /// servers off in Octopod or back on (bound to the names), asking Codex to trust a folder
    /// (bound to the agent and the folder), attaching to a Studio terminal window (bound to the
    /// window), and saving, editing, confirming or deleting a note (bound to the note and its
    /// text). A doctor's
    /// hook test is checked in its handler (`hookTestRefusal`): its statement is the stored
    /// test's content. Throws when the store cannot say whether a request needs a proof: the
    /// caller refuses it rather than let it through without one.
    func presenceStatement(for message: ClientMessage) throws -> (PresenceStatement, PresenceProof?)? {
        switch message {
        case .decide(let id, .allow, _, let proof, let scope, let form, let switchMode):
            // An allow "for this session" adds a rule the agent then applies by itself: it
            // needs a proof even for a request the rules merely do not cover.
            guard let record = try store.pendingDecisions().first(where: { $0.id == id }),
                  record.question == nil, record.ruleReason != Self.undecidedReason || scope == .session
            else { return nil }
            // The proof is for this approval as asked: its scope, its mode and its values.
            return (.approve(record, scope: scope, form: form, switchMode: switchMode), proof)
        case .resumeSession(let sessionId, let proof), .wakeSession(let sessionId, let proof):
            // The session's own mode is what the resumed agent runs in: one that does more
            // without asking than `rules` needs the user, as a start in it does.
            guard let session = try session(sessionId), session.permissionMode.runNeedsPresence else {
                return nil
            }
            return (.resume(sessionId: sessionId, mode: session.permissionMode), proof)
        case .startSession(let path, let prompt, let mode, let agent, let model, let effort, let isolation, let proof, let origin, _):
            // A proposal's brief starts an agent the supervisor described: a laptop proves it
            // for that brief's stored content, whatever its mode.
            if let origin, origin.proposalId != nil { return (try briefStatement(origin), proof) }
            // A prompt that names a file outside the folder or a secret, or runs a command that
            // writes the agent's configuration: proven for the exact prompt, the agent and the
            // mode (SEC2).
            if let prompt, Self.textNeedsPresence(prompt, agent: agent ?? .claude, base: path, roots: [path]) {
                let statement = PresenceStatement.startPrompt(
                    projectPath: path, mode: mode, agent: agent ?? .claude, prompt: prompt, isolation: isolation, model: model,
                    effort: effort)
                return (statement, proof)
            }
            let run = StartRun(agent: agent ?? .claude, prompt: prompt, conversationId: nil, isolation: isolation, model: model, effort: effort)
            return Self.startStatement(path, mode, run, proof)
        case .resumeConversation(let path, let agent, let conversationId, let mode, let model, let effort, let proof):
            let run = StartRun(agent: agent, prompt: nil, conversationId: conversationId, isolation: nil, model: model, effort: effort)
            return Self.startStatement(path, mode, run, proof)
        case .authorizeAttach(let window, let proof):
            // Typing into an agent's own TUI on the Studio: a laptop proves it for this window.
            return (.attach(window: window), proof)
        case .addSupervisorNote(let path, let text, let proof):
            // A note is durable memory every later run reads (SEC1 I3), as a proposed one is.
            return (.addNote(projectPath: path, text: text), proof)
        case .editNote(let id, let text, let proof):
            return (.editNote(id: id, text: text), proof)
        case .confirmNote(let id, let proof):
            return (.confirmNote(id: id), proof)
        case .deleteSupervisorNote(let path, let id, let proof):
            return (.deleteNote(projectPath: path, id: id), proof)
        case .addProjectSource(let path, let kind, let depth, _, let proof):
            return (.addSource(path: path, kind: kind, depth: depth ?? ProjectSourceLimits.depths.lowerBound), proof)
        case .removeProjectSource(let path, let proof):
            return (.removeSource(path: path), proof)
        case .runCommand(let sessionId, let command, let proof, _):
            // A store that cannot say which agent it is asks for a proof all the same.
            let agent: AgentKind
            var textNeeds = false
            do {
                guard let found = try session(sessionId) else { return nil }
                agent = found.agent
                // A compact's instructions, a goal or a custom review's request reach the agent
                // as text: proven as a laptop's message would be (`TextPresence`, SEC3).
                textNeeds = TextPresence.text(of: command).map { sessionTextNeedsPresence($0, session: found) } ?? false
            } catch {
                agent = .unknown
            }
            guard textNeeds || Self.commandNeedsPresence(command, agent: agent) else { return nil }
            return (.command(sessionId: sessionId, command: command), proof)
        case .setSessionMode(let sessionId, let mode, let proof):
            return modeStatement(sessionId, mode).map { ($0, proof) }
        case .runSuggestedUpdate(let id, let facts, let proof):
            return (.runUpdate(suggestionId: id, facts: facts), proof)
        case .openSoftwareUpdate(let proof):
            return (.openSoftwareUpdate, proof)
        case .endLingeringSessions(let ids, let proof):
            // It ends running processes: a laptop proves it for exactly these ids.
            return (.endLingering(ids: ids), proof)
        case .skipLingeringCheck(let proof):
            return (.skipLingeringCheck, proof)
        case .purgeCleanup(let id, let proof):
            // Deleting from the Trash for good cannot be undone; a restore needs no proof.
            return (.purgeCleanup(id: id), proof)
        case .applyConfigChange(let messageId, let proof):
            return (configChangeStatement(messageId, undo: false), proof)
        case .undoConfigChange(let messageId, let proof):
            return (configChangeStatement(messageId, undo: true), proof)
        case .giveGrant(let draft, let proof):
            // A standing grant lets the Supervisor act without a click: only the user, present.
            return (.giveGrant(draft), proof)
        case .trustFolder(let agent, let path, let proof):
            // Codex then runs Allow everything there without asking: a laptop proves it for
            // exactly this agent and folder.
            return (.trustFolder(agent: agent, path: path), proof)
        case .confirmMcpChange(let token, let proof):
            // An MCP server runs programs and reaches addresses as the user: a laptop proves it
            // for exactly the commands the preview showed. A token the host does not hold
            // signs as nothing a proof can match, and is then refused as expired.
            let statement = mcpConfig.held(token).map(PresenceStatement.mcpChange) ?? .mcpChange(token: token, commandHash: "")
            return (statement, proof)
        case .setMcpServersOff(let agent, let names, let off, let proof):
            // It changes what every session of the agent loads: a laptop proves it for
            // exactly these names, this agent and this direction.
            return (.mcpUse(agent: agent, names: names, off: off), proof)
        case .actOnProposal(let id, _, let proof):
            // A saved or retired note (durable memory) and a saved plan (what a goal's grant
            // covers): a laptop proves it for the record's stored action (Z3 M3).
            guard let action = try supervisor?.storedAction(id), SupervisorService.actNeedsPresence(action) else { return nil }
            return (.actOnProposal(proposalId: id, action: action), proof)
        default:
            return nil
        }
    }

    /// Bound to the change the host stored with the message (its files' new hashes); a
    /// message the store cannot read, or that holds no change, signs as one with no files and
    /// is then refused by the handler.
    private func configChangeStatement(_ messageId: UUID, undo: Bool) -> PresenceStatement {
        let files = ((try? supervisor?.configChange(messageId: messageId)) ?? nil)?.files ?? []
        return .configChange(messageId: messageId, undo: undo, newHashes: files.map(\.newSHA256))
    }

    /// Bound to the content the host stored (`storedBriefStart`): the brief or the revision the
    /// start names, or for a batch the ordered list of its ticked briefs. Content that cannot be
    /// found throws its refusal: the request is refused outright, from any connection.
    private func briefStatement(_ origin: StartOrigin) throws -> PresenceStatement {
        let stored = try storedBriefStart(origin).get()
        guard let batch = stored.batch else {
            return .startBrief(proposalId: stored.proposalId, brief: origin.briefIndex ?? 0, content: stored.brief)
        }
        return .startBriefs(proposalId: stored.proposalId, rows: batch.rows, contents: batch.briefs)
    }

    /// What one proof may be used for once: a batch's proof once per row it starts.
    static func proofUse(_ message: ClientMessage) -> String? {
        guard case .startSession(_, _, _, _, _, _, _, _, let origin?, _) = message, origin.batch != nil else { return nil }
        return "brief \(origin.briefIndex ?? 0)"
    }

    /// What a start runs, as the request carries it (nil: the host's default).
    struct StartRun {
        let agent: AgentKind
        let prompt: String?
        let conversationId: String?
        let isolation: SessionIsolation?
        let model: String?
        let effort: String?
    }

    /// Bound to the agent, the prompt, the conversation resumed (SEC1 M1), and the isolation,
    /// model and effort (SEC4).
    private static func startStatement(
        _ path: String, _ mode: PermissionMode?, _ run: StartRun, _ proof: PresenceProof?
    ) -> (PresenceStatement, PresenceProof?)? {
        guard let mode, mode.runNeedsPresence else { return nil }
        let statement = PresenceStatement.start(
            projectPath: path, mode: mode, agent: run.agent, prompt: run.prompt, conversationId: run.conversationId,
            isolation: run.isolation, model: run.model, effort: run.effort)
        return (statement, proof)
    }

    /// Nil when `message` may be applied for `client`; otherwise the error to answer with.
    /// A remote request whose need for a proof the store cannot tell is refused.
    func presenceRefusal(_ message: ClientMessage, client: ClientOutbox?) -> ServerMessage? {
        let connection = client?.presence ?? .local
        let found: (PresenceStatement, PresenceProof?)?
        do {
            found = try presenceStatement(for: message)
        } catch let refused as ToolRefusal {
            // A start whose stored brief cannot be found: refused whoever asks.
            return .error(refused.reason)
        } catch {
            guard connection != .local else { return nil }
            log("host: refused a remote request whose need for presence the store could not tell: \(error)")
            return .error(HostErrorText.storeFailure)
        }
        guard let (statement, proof) = found else { return nil }
        guard let refusal = presence.check(proof, for: statement, from: connection, now: clock(), use: Self.proofUse(message))
        else { return nil }
        log("host: refused a request that needs presence from a remote client: \(refusal)")
        // A laptop from before SEC1 signs no note change and the old start: say to update it.
        if refusal == .missing || refusal == .invalid, Self.isBoundForm(statement),
           client?.features.contains(.boundPresence) == false {
            return .error(Self.oldLaptopRefusal)
        }
        if case .setSessionMode(let sessionId, _, _) = message {
            return .error(Self.modeRefusal(refusal.message, sessionId: sessionId))
        }
        if case .giveGrant = message { return .error(SupervisorService.grantPresence) }
        // Text that needs a proof: without one, `presenceRequired`, so the client signs and sends again.
        if case .startPrompt = statement { return Self.textRefusal(refusal) }
        if case .runCommand(_, let command, _, _) = message, TextPresence.text(of: command) != nil { return Self.textRefusal(refusal) }
        return .error(refusal.message)
    }

    /// What a laptop whose Octopod does not sign the SEC1 forms is told.
    static let oldLaptopRefusal =
        "Not done: this Studio needs a newer Touch ID confirmation than this laptop's Octopod makes. Update Octopod on this laptop."

    /// The statements a laptop signs only once it announces `ClientFeature.boundPresence`.
    static func isBoundForm(_ statement: PresenceStatement) -> Bool {
        switch statement {
        case .start(_, _, _?), .addNote, .editNote, .confirmNote, .deleteNote: true
        default: false
        }
    }

    /// Nil when `client` may run the hook test of `messageId`; otherwise the refusal. A
    /// remote client's proof must sign the content the supervisor stored with the message
    /// (`SupervisorService.hookTestStatement`); for a message that holds no hook test it signs
    /// nothing any proof can match.
    func hookTestRefusal(_ messageId: UUID, proof: PresenceProof?, supervisor: SupervisorService, client: ClientOutbox?) async
        -> ServerMessage?
    {
        let statement = await supervisor.hookTestStatement(messageId) ?? .hookTest(messageId: messageId, detailHash: "")
        guard let refusal = presence.check(proof, for: statement, from: client?.presence ?? .local, now: clock()) else { return nil }
        log("host: refused a hook test from a remote client: \(refusal)")
        return .error(refusal.message)
    }
}
