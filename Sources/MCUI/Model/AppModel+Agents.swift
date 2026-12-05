import Foundation
import MCProtocol
import SwiftUI

/// A composer chip's menu.
public enum ComposerMenu: Equatable, Sendable {
    case agent, model, effort
}

/// What the open session can change about itself, for its chips, header and banners.
public struct SessionLifecycleModel: Equatable, Sendable {
    public let agent: AgentKind
    /// The model's label and id; nil while it runs the agent's default.
    public let modelLabel: String?
    public let model: String?
    public let effort: String?
    public let models: [AgentModelOption]
    public let efforts: [String]
    /// The change sent and not yet confirmed, if any ("Switching…").
    public let pending: ModelChange?
    /// A restart or resume of this session is in progress.
    public let isBusy: Bool
    public let restartAvailable: Bool
    public let needsLogin: Bool
    /// The session runs no turn: the host takes a model change or a restart now.
    public let isSettled: Bool
    /// The host reported this session's lifecycle or the agent's models (a host without
    /// lifecycle support reports neither: the chips stay plain).
    public let isKnown: Bool
    /// The host applies a model or effort change at once, also while a turn runs (a
    /// structured session whose catalog lists its models).
    public var takesChangesMidTurn = false

    public var isSwitching: Bool { pending != nil }
    /// A model or effort can be chosen now.
    public var canChooseModel: Bool { (isSettled || takesChangesMidTurn) && !isSwitching && !isBusy }
}

/// The session lifecycle intents: model and effort, restart, resume, sign-in and updates.
extension AppModel {
    /// The one reducer for what the host says about agents and session lifecycles: the
    /// store keeps it, and what derives from it follows (the "Needs you" queue reads
    /// `needsLogin`).
    func applyAgentMessage(_ message: ServerMessage) {
        agents.apply(message)
        switch message {
        case .loginCompleted:
            showToast(.info, "Signed in again")
        case .sessionLifecycle:
            rebuildAttention()
        default:
            break
        }
    }

    // MARK: Session state

    /// The lifecycle of the shown (live) session.
    public func lifecycle(for session: SessionRowModel) -> SessionLifecycleModel {
        let state = agents.lifecycles[session.id]
        let pending = agents.switching[session.id]
        let model = pending?.model ?? state?.model
        let effort = pending?.effort ?? state?.effort
        return SessionLifecycleModel(
            agent: session.agent,
            modelLabel: agents.modelLabel(model, agent: session.agent),
            model: model,
            effort: effort,
            models: agents.models(of: session.agent),
            efforts: agents.efforts(of: session.agent, model: model),
            pending: pending,
            isBusy: state?.busy == true || agents.restarting.contains(session.id),
            restartAvailable: state?.restartAvailable == true,
            needsLogin: state?.needsLogin == true,
            isSettled: session.status != .working && session.status != .waitingOnMe,
            isKnown: state != nil || !agents.models(of: session.agent).isEmpty
        )

    }

    // MARK: Composer menus

    public func toggleComposerMenu(_ menu: ComposerMenu) {
        composerMenu = composerMenu == menu ? nil : menu
    }

    public func closeComposerMenu() {
        composerMenu = nil
    }

    /// Switches the open session's model (Claude restarts it, keeping the conversation).
    public func chooseSessionModel(_ model: String) {
        changeSelectedSession(ModelChange(model: model, effort: nil))
    }

    public func chooseSessionEffort(_ effort: String) {
        changeSelectedSession(ModelChange(model: nil, effort: effort))
    }

    private func changeSelectedSession(_ change: ModelChange) {
        composerMenu = nil
        guard let session = selectedSession, connection == .connected else { return }
        let current = menuChoices(for: session).lifecycle
        guard current.canChooseModel else { return }
        guard change.model.map({ $0 != current.model }) ?? true, change.effort.map({ $0 != current.effort }) ?? true
        else { return }
        changeModel(sessionId: session.id, change)
    }

    /// Sends a model or effort change and shows the session as switching until the host
    /// confirms it: the composer's menus and a supervisor's "Change model" card.
    func changeModel(sessionId: String, _ change: ModelChange) {
        agents.markSwitching(sessionId, change)
        onSend(.setSessionModel(sessionId: sessionId, model: change.model, effort: change.effort))
    }

    // MARK: Restart and resume

    /// Restarts a live, idle session on the installed build, keeping its conversation.
    public func restartSession(_ sessionId: String) {
        guard let session = sessionRows.first(where: { $0.id == sessionId }), connection == .connected else { return }
        let current = lifecycle(for: session)
        guard current.isSettled, !current.isBusy else { return }
        agents.markRestarting(sessionId)
        onSend(.restartSession(sessionId: sessionId))
    }

    /// The Session menu's Restart: the shown session, when a restart would apply an update.
    public var canRestartShownSession: Bool {
        guard selection.area == .sessions, let session = selectedSession else { return false }
        let current = lifecycle(for: session)
        return current.restartAvailable && current.isSettled && !current.isBusy
    }

    public func restartShownSession() {
        guard canRestartShownSession, let id = selection.sessionId else { return }
        restartSession(id)
    }

    /// The conversation an ended session ran, when it is known: Claude's is the session id
    /// (the host starts it with `--session-id`), Codex's only once listed for the project.
    func conversationId(ofEnded session: SessionRowModel) -> String? {
        if session.agent == .claude {
            return session.id
        }
        return agents.conversations[session.projectPath]?.first { $0.id == session.id }?.id
    }

    /// An ended session's Resume: continues its conversation in a new session, or (when the
    /// conversation is not known) opens the resume list for its project.
    public func resumeEnded(_ session: SessionRowModel) {
        guard let conversationId = conversationId(ofEnded: session) else {
            beginResume(projectPath: session.projectPath)
            return
        }
        // The ended session's own mode: resuming carries on as it was, whatever was used last.
        resume(projectPath: session.projectPath, agent: session.agent, conversationId: conversationId, mode: session.permissionMode)
    }

    func resume(projectPath: String, agent: AgentKind, conversationId: String, mode: PermissionMode) {
        awaitingStart = (projectPath, clock())
        sendStart(
            projectPath: projectPath, mode: mode, agent: agent, prompt: nil, conversationId: conversationId, declined: startDeclined
        ) { proof in
            .resumeConversation(
                projectPath: projectPath, agent: agent, conversationId: conversationId, permissionMode: mode, proof: proof)
        }
    }

    // MARK: Sign-in

    static let codexSignInReason = "sign Codex in on the Studio"
    static let updateReason = "update the agent on the Studio"

    /// Starts signing the host's agent in again; the sheet opens in the asking window. Codex
    /// asks the host for its page at once, signed from a laptop (one Touch ID; a declined
    /// prompt closes the sheet); Claude waits for "Open sign-in in terminal".
    public func beginLogin(_ agent: AgentKind, from origin: LoginOrigin = .session) {
        guard connection == .connected else {
            showToast(.error, "Connect to the host to sign in.")
            return
        }
        endLoginForward()
        agents.startLogin(agent, origin: origin)
        guard agent != .claude else { return }
        sendProven(.signIn(agent: agent), reason: Self.codexSignInReason, declined: { [self] in
            if agents.login?.agent == agent { agents.endLogin() }
        }) { proof in
            .beginLogin(agent: agent, proof: proof)
        }
    }

    /// Why "Open sign-in in terminal" can't be used now, or nil when it can.
    public var signInTerminalUnavailable: String? {
        guard connection == .connected else { return "Connect to the Studio first." }
        guard hostFeatures.contains(.signInTerminal) else {
            return "The Studio’s Octopod is too old to open it. Update it, or run claude auth login in a terminal on the Studio."
        }
        return nil
    }

    static let signInTerminalReason = "open Claude sign-in on the Studio"

    /// "Open sign-in in terminal": the host opens Claude's sign-in window and names it. From
    /// a laptop the request is signed (one Touch ID); a declined prompt sends nothing.
    public func openSignInTerminal() {
        guard let flow = agents.login, flow.phase == .terminal(.ready), signInTerminalUnavailable == nil else { return }
        agents.markTerminalOpening()
        let agent = flow.agent
        sendProven(.signIn(agent: agent), reason: Self.signInTerminalReason, declined: { [self] in
            agents.markTerminalReady()
        }) { proof in
            .openSignInTerminal(agent: agent, proof: proof)
        }
    }

    /// "Open in browser" for Codex's page: forwarded to the Studio first on a client.
    public func openLoginPage() {
        Task { await openLoginPageNow() }
    }

    func openLoginPageNow() async {
        guard let flow = agents.login, let url = flow.prompt?.link.url, flow.opening != .opening else { return }
        agents.setLoginOpening(.opening)
        let opened = await signIn.openLogin(url, agent: flow.agent)
        // The sheet may have been closed or started again meanwhile: then nothing is kept open.
        guard let now = agents.login, now.agent == flow.agent, now.prompt == flow.prompt else {
            if case .opened(let port?) = opened { signIn.stopLoginForward(flow.agent, port: port) }
            return
        }
        agents.setLoginOpening(opened)
    }

    /// Cancel or Done: stops a sign-in still running on the host, and closes the sheet.
    public func closeLogin() {
        guard let flow = agents.login else { return }
        if !flow.isFinished, flow.phase != .terminal(.ready) {
            onSend(.cancelLogin(agent: flow.agent))
        }
        endLoginForward()
        agents.endLogin()
    }

    /// "Try again" after a failure.
    public func retryLogin() {
        guard let flow = agents.login else { return }
        beginLogin(flow.agent, from: flow.origin)
    }

    /// While the sign-in sheet is up the window's keys stay away from what is behind it;
    /// Escape closes it.
    func handleLoginKey(_ input: KeyInput) -> Bool {
        guard input.modifiers.isEmpty, input.key == KeyEquivalent.escape.character else { return false }
        closeLogin()
        return true
    }

    /// Ends the forward this Mac opened for the sign-in's page, if any.
    private func endLoginForward() {
        guard let flow = agents.login, case .opened(let port?) = flow.opening else { return }
        signIn.stopLoginForward(flow.agent, port: port)
    }

    // MARK: Updates

    /// Updates the agent's CLI on the host (Codex sessions are resumed on the new build).
    /// From a laptop the request is signed (one Touch ID); a declined prompt sends nothing.
    public func updateAgent(_ agent: AgentKind) {
        guard connection == .connected, agents.updates[agent]?.phase != .started else { return }
        agents.markUpdating(agent)
        sendProven(.updateAgent(agent: agent), reason: Self.updateReason, declined: { [self] in
            agents.cancelUpdating(agent)
        }) { proof in
            .updateAgent(agent: agent, proof: proof)
        }
    }

    /// Asks the host for its agents again (Settings → Agents, Refresh).
    public func refreshAgents() {
        guard connection == .connected else { return }
        onSend(.listAgents)
    }
}
