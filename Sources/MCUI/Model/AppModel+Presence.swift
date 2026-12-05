import Foundation
import MCCore
import MCProtocol

/// Requests the host applies from a laptop only with a presence proof (W4-SEC2): approving
/// a dangerous request, starting or resuming a session that does not ask, and handing a
/// session to a terminal. With an approval key on this Mac each is signed first (Touch ID);
/// without one it goes as it is, and a host that wants a proof refuses it with a message.
extension AppModel {
    static let presenceRefusedMessage = "Not sent: confirming it with Touch ID is required."
    static let startReason = "start a session that does not ask before acting"
    static let commandReason = "run a command that changes what the agent may do or load"
    static let modeReason = "let the agent do more without asking"
    static let noteAddReason = "save a note the Supervisor reads in every later run"
    static let noteEditReason = "change a note the Supervisor reads in every later run"
    static let noteConfirmReason = "vouch again for a note the Supervisor reads"
    static let noteDeleteReason = "delete a note the Supervisor reads"

    /// The Touch ID reason for attaching to the Studio window `window`: the exact action.
    static func attachReason(_ window: String) -> String {
        "type into the Studio terminal “\(window)”"
    }

    static let attachNoKeyMessage =
        "This laptop has no approval key on the Studio, so it can’t show the Studio’s terminal. Set up access again in Settings › Security."

    /// The proof a live terminal needs before it attaches to `window` through `mc-relay`: none
    /// for an older host, else the person's Touch ID for exactly this window.
    public func terminalProof(window: String) async -> TerminalProof {
        guard hostBindsPresence else { return .notNeeded }
        guard let signer = presenceSigner, signer.hasKey else { return .refused(Self.attachNoKeyMessage) }
        guard let proof = await signer.sign(.attach(window: window), reason: Self.attachReason(window)) else {
            return .refused(Self.presenceRefusedMessage)
        }
        return .proof(proof)
    }

    /// A host that checks the bound forms (SEC1): note changes, terminal attach, bound starts.
    var hostBindsPresence: Bool { hostFeatures.contains(.boundPresence) }

    /// Sends a note change: signed for a host that checks it (`HostFeature.boundPresence`), as
    /// it is for an older one. `declined` runs when the person did not confirm.
    func sendNoteChange(
        _ statement: PresenceStatement, reason: String, declined: (@MainActor () -> Void)? = nil,
        _ make: @escaping @MainActor (PresenceProof?) -> ClientMessage
    ) {
        guard hostBindsPresence else {
            onSend(make(nil))
            return
        }
        sendProven(statement, reason: reason, declined: declined, make)
    }

    /// The Touch ID prompt for text that needs a proof: the exact text, so the person sees
    /// what they confirm.
    static func textReason(_ text: String) -> String {
        "send this text, which names a file outside the project or one that holds secrets, or changes the agent's settings: \u{201C}\(text)\u{201D}"
    }

    /// Whether `text` to session `sessionId` needs a proof by the host's rule (`TextPresence`),
    /// judged from what this Mac knows: the session's project, agent and catalog.
    func textNeedsPresence(_ text: String, sessionId: String) -> Bool {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return false }
        let names = TextPresence.configNames(catalog(for: sessionId)?.commands ?? [])
        return TextPresence.needsPresence(
            text, agent: session.agent, base: session.projectPath, roots: [session.projectPath], configNames: names)
    }

    /// Whether an approval of `record` is signed (and so replaces the app lock's prompt):
    /// a dangerous one, and any allow "for this session", which the host never takes from a
    /// laptop without a proof.
    func signsApproval(of record: DecisionRecord, scope: DecisionScope? = nil) -> Bool {
        guard let signer = presenceSigner, signer.hasKey else { return false }
        return record.question == nil && (AppLock.isDangerous(record) || scope == .session)
    }

    /// Sends `make(proof)`, signed when this Mac has a key; nothing when the person declined,
    /// and then `declined` runs.
    func sendProven(
        _ statement: PresenceStatement, reason: String, declined: (@MainActor () -> Void)? = nil,
        _ make: @escaping @MainActor (PresenceProof?) -> ClientMessage
    ) {
        prove(statement, reason: reason, declined: declined) { [weak self] proof in
            self?.onSend(make(proof))
        }
    }

    /// Runs `body` with a proof of `statement`: signed when this Mac has a key, nil without
    /// one. When the person declined, `body` does not run and `declined` does.
    func prove(
        _ statement: PresenceStatement, reason: String, declined: (@MainActor () -> Void)? = nil,
        _ body: @escaping @MainActor (PresenceProof?) -> Void
    ) {
        guard let signer = presenceSigner, signer.hasKey else {
            body(nil)
            return
        }
        confirming {
            guard let proof = await signer.sign(statement, reason: reason) else {
                self.showToast(.error, Self.presenceRefusedMessage)
                declined?()
                return
            }
            body(proof)
        }
    }

    /// Runs `work` (a prompt and what follows it) as a task the model keeps until it ends.
    func confirming(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        confirmations[id] = Task {
            await work()
            confirmations[id] = nil
        }
    }

    /// Returns once every confirmation started so far has ended, and every one they started
    /// meanwhile: its prompt answered, and what it sends sent or its refusal shown.
    func confirmationsSettled() async {
        while let next = confirmations.values.first {
            await next.value
        }
    }

    /// Starting in a mode that asks nothing (or accepts edits itself) is proven; `.rules` and
    /// `.plan` are not (`PermissionMode.runNeedsPresence`, the host's rule too).
    /// A prompt the host would want a proof for (`TextPresence`: a mention outside the folder
    /// or of a secret, a command that writes the agent's configuration) is proven with the
    /// prompt, the agent, the mode, the checkout, the model and the effort, the prompt shown in
    /// the Touch ID prompt. Otherwise, for a host that checks it (`HostFeature.boundPresence`)
    /// the proof binds the mode, the agent, the prompt, the conversation resumed, the checkout,
    /// the model and the effort; an older host checks the path and mode only.
    func sendStart(
        projectPath: String, mode: PermissionMode, agent: AgentKind, prompt: String?, conversationId: String?,
        isolation: SessionIsolation? = nil, model: String? = nil, effort: String? = nil,
        declined: (@MainActor () -> Void)? = nil, _ make: @escaping @MainActor (PresenceProof?) -> ClientMessage
    ) {
        if let prompt, TextPresence.needsPresence(prompt, agent: agent, base: projectPath, roots: [projectPath]) {
            let statement = PresenceStatement.startPrompt(
                projectPath: projectPath, mode: mode, agent: agent, prompt: prompt, isolation: isolation, model: model, effort: effort)
            return sendProven(statement, reason: Self.textReason(prompt), declined: declined, make)
        }
        // The host may still want a proof (a link in the folder that leads out): kept to sign then.
        textStartResend = prompt.map {
            let statement = PresenceStatement.startPrompt(
                projectPath: projectPath, mode: mode, agent: agent, prompt: $0, isolation: isolation, model: model, effort: effort)
            return (projectPath, $0, statement, make)
        }
        guard mode.runNeedsPresence else {
            onSend(make(nil))
            return
        }
        let statement: PresenceStatement = hostBindsPresence
            ? .start(
                projectPath: projectPath, mode: mode, agent: agent, prompt: prompt, conversationId: conversationId,
                isolation: isolation, model: model, effort: effort)
            : .start(projectPath: projectPath, mode: mode)
        sendProven(statement, reason: Self.startReason, declined: declined, make)
    }

    /// Sends `runCommand`: signed when the command needs presence (`SessionCommand.needsPresence`),
    /// as the host checks with the agent's own table.
    func sendCommand(_ command: SessionCommand, sessionId: String, requestId: UUID? = nil) {
        if let requestId {
            rememberForWake(.runCommand(sessionId: sessionId, command: command, requestId: requestId), sessionId: sessionId, id: requestId)
        }
        // A compact's instructions, a goal or a custom review's request: text, proven as a message.
        let text = TextPresence.text(of: command).flatMap { textNeedsPresence($0, sessionId: sessionId) ? $0 : nil }
        guard command.needsPresence || text != nil else {
            onSend(.runCommand(sessionId: sessionId, command: command, requestId: requestId))
            return
        }
        let reason = text.map(Self.textReason) ?? Self.commandReason
        sendProven(.command(sessionId: sessionId, command: command), reason: reason) { proof in
            .runCommand(sessionId: sessionId, command: command, proof: proof, requestId: requestId)
        }
    }
}
