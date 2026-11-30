import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// CDX1: New session checks Codex's trust of the folder, never sends Allow everything to a
/// folder Codex does not trust, offers **Trust this folder in Codex** (exactly the folder it
/// shows, signed for that folder) and **Use Rules engine instead**, and keeps its draft when a
/// start or a resume fails, with the host's reason. An older host gets the old behaviour.
@MainActor
struct FolderTrustClientTests {
    static let path = "/Users/me/code/atelier"
    static let codexConversation = AgentFixtures.conversations[1].id
    let sent = SentMessages()

    func model(features: Set<HostFeature> = [.structuredSessions, .structuredErrors, .folderTrust, .startOutcomes]) -> AppModel {
        let model = AgentFixtures.model(sent: sent)
        model.apply(hostFeatures: features)
        return model
    }

    /// New session in atelier with Codex, Allow everything, a name and a first prompt.
    func composing(_ model: AppModel, mode: PermissionMode = .bypass) {
        model.beginNewSession()
        model.chooseProject(Self.path)
        model.chooseAgent(.codex)
        model.choosePermissionMode(mode)
        model.newSessionName = "Grid polish"
        model.newSessionPrompt = "Tidy the gallery grid spacing"
    }

    static func trust(_ state: FolderTrust.State, failure: String? = nil) -> ServerMessage {
        .folderTrust(FolderTrust(agent: .codex, projectPath: path, shownPath: "~/code/atelier", state: state, failure: failure))
    }

    var starts: [ClientMessage] {
        sent.all.filter { if case .startSession = $0 { true } else if case .resumeConversation = $0 { true } else { false } }
    }

    // MARK: The trust read

    @Test func theTrustIsReadOnceCodexAndTheFolderArePicked() {
        let model = model()
        composing(model)
        #expect(sent.all.filter { $0 == .readFolderTrust(agent: .codex, projectPath: Self.path) }.count == 1)
        #expect(model.newSessionBypassBlock == .checking)
        model.apply(Self.trust(.trusted))
        #expect(model.newSessionBypassBlock == nil)
        // Claude keeps no such record: nothing is asked, nothing is blocked.
        model.chooseAgent(.claude)
        #expect(model.newSessionTrustPath == nil && model.newSessionBypassBlock == nil)
        model.cancelTrustFolder()
        // Back to Codex with the arrow keys, in another folder: that folder is asked about.
        model.newSessionProjectPath = "/Users/me/code/billing-api"
        model.moveAgent(by: -1)
        #expect(model.newSessionAgent == .codex)
        #expect(sent.all.last == .readFolderTrust(agent: .codex, projectPath: "/Users/me/code/billing-api"))
        model.newSessionProjectPath = Self.path
        // An answer nobody asked for is not kept.
        model.apply(.folderTrust(FolderTrust(agent: .codex, projectPath: "/elsewhere", shownPath: "/elsewhere", state: .trusted)))
        #expect(model.folderTrust["/elsewhere"] == nil)
    }

    @Test func anUntrustedFolderNeverGetsAllowEverything() {
        let model = model()
        composing(model)
        model.apply(Self.trust(.untrusted))
        #expect(model.newSessionBypassBlock == .untrusted)
        model.goToNewSessionStep(.prompt)
        model.submitNewSession()
        #expect(starts.isEmpty)
        #expect(model.isComposingSession && model.newSessionStep == .permissions)
        // The other modes start; the folder's trust does not matter to them.
        for mode in [PermissionMode.rules, .acceptEdits, .plan] {
            model.newSessionPermissionMode = mode
            #expect(model.newSessionBypassBlock == nil)
        }
        model.newSessionPermissionMode = .bypass
        model.useRulesInstead()
        #expect(model.newSessionPermissionMode == .rules)
        model.submitNewSession()
        guard case .startSession(_, _, .rules?, .codex?, _, _, _, _, _, _)? = starts.last else {
            Issue.record("\(sent.all)")
            return
        }
    }

    @Test func aTrustThatCannotBeReadBlocksToo() {
        let model = model()
        composing(model)
        model.apply(Self.trust(.unknown, failure: "Codex is not installed or not signed in on the Studio."))
        #expect(model.newSessionBypassBlock == .unreadable("Codex is not installed or not signed in on the Studio."))
        model.apply(.failure(HostError(.busy, message: "busy", subject: HostErrorSubject(request: RequestName.readFolderTrust, path: Self.path))))
        #expect(model.newSessionBypassBlock == .unreadable("busy") && model.toast == nil)
        model.apply(Self.trust(.unknown))
        #expect(model.newSessionBypassBlock == .unreadable(AppModel.trustUnknownText))
        model.checkFolderTrustAgain()
        #expect(model.newSessionBypassBlock == .checking)
        // Nothing to confirm before the host answered.
        model.beginTrustFolder()
        #expect(model.newSessionTrust?.isConfirming == false)
        #expect(sent.all.filter { $0 == .readFolderTrust(agent: .codex, projectPath: Self.path) }.count == 2)
        model.submitNewSession()
        #expect(starts.isEmpty)
    }

    /// A session's own worktree is a new folder: Codex trusts none yet.
    @Test func aNewWorktreeIsAFolderCodexDoesNotTrust() {
        let model = model()
        composing(model)
        model.apply(Self.trust(.trusted))
        model.git.newSessionIsolation = .worktree
        #expect(model.newSessionBypassBlock == .worktree)
        model.git.newSessionIsolation = .sameCheckout
        #expect(model.newSessionBypassBlock == nil)
    }

    // MARK: The trust action

    @Test func theConfirmationShowsExactlyTheFolderThatIsSentAndTouchIDSignsIt() async {
        let model = model()
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        composing(model)
        model.confirmTrustFolder()
        #expect(!sent.all.contains { if case .trustFolder = $0 { true } else { false } })
        model.apply(Self.trust(.untrusted))
        model.beginTrustFolder()
        #expect(model.trustFolderConfirmation == "Codex will record that it trusts ~/code/atelier.")
        model.cancelTrustFolder()
        #expect(model.newSessionTrust?.isConfirming == false)
        model.beginTrustFolder()
        model.confirmTrustFolder()
        #expect(model.newSessionTrust?.isRecording == true)
        // While Codex is asked, the trust is not read again.
        model.checkFolderTrustAgain()
        #expect(model.newSessionTrust?.isRecording == true)
        await confirmed(model)
        #expect(signer.signed == [.trustFolder(agent: .codex, path: Self.path)])
        guard case .trustFolder(.codex, let path, let proof?)? = sent.all.last else {
            Issue.record("\(sent.all)")
            return
        }
        #expect(path == Self.path && model.trustFolderConfirmation?.contains("atelier") == true && !proof.signature.isEmpty)
        // Allow everything stays blocked until the host's new reading says trusted.
        #expect(model.newSessionBypassBlock == .untrusted)
        model.apply(Self.trust(.trusted))
        #expect(model.newSessionBypassBlock == nil && model.toast == nil)
        // Trusted, and Codex recorded another folder too: said once, as the note is gone.
        let report = "Codex also recorded trust for other folders: ~/code."
        model.apply(Self.trust(.trusted, failure: report))
        #expect(model.newSessionBypassBlock == nil && model.toast?.message == report && model.toast?.kind == .info)
    }

    @Test func aDeclinedTouchIDOrAFailedTrustIsShown() async {
        let model = model()
        let signer = FakePresenceSigner()
        signer.declines = true
        model.presenceSigner = signer
        composing(model)
        model.apply(Self.trust(.untrusted))
        model.beginTrustFolder()
        model.confirmTrustFolder()
        await confirmed(model)
        #expect(model.newSessionTrust?.isRecording == false)
        #expect(!sent.all.contains { if case .trustFolder = $0 { true } else { false } })
        signer.declines = false
        model.beginTrustFolder()
        model.confirmTrustFolder()
        await confirmed(model)
        model.apply(Self.trust(.untrusted, failure: "Codex did not record that it trusts this folder."))
        #expect(model.newSessionTrust?.failure == "Codex did not record that it trusts this folder.")
        #expect(model.newSessionBypassBlock == .untrusted)
        model.dismissToast()
        model.apply(.failure(HostError(
            .presenceRequired, message: "Touch ID needed", subject: HostErrorSubject(request: RequestName.trustFolder, path: Self.path))))
        #expect(model.newSessionTrust?.failure == "Touch ID needed" && model.toast == nil)
    }

    // MARK: A failed start keeps the draft

    @Test func aRefusedStartShowsTheReasonAndKeepsTheDraft() {
        let model = model()
        composing(model, mode: .rules)
        model.submitNewSession()
        #expect(starts.count == 1 && model.newSessionStarting && model.isComposingSession)
        model.submitNewSession()
        #expect(starts.count == 1)
        let reason = "Codex doesn't trust ~/code/atelier, so it refuses Allow everything there."
        model.apply(.failure(HostError(
            .failed, message: reason, subject: HostErrorSubject(request: RequestName.startSession, path: Self.path), reason: .untrustedFolder)))
        #expect(model.isComposingSession && !model.newSessionStarting)
        #expect(model.newSessionStartFailure == reason && model.toast == nil)
        #expect(model.newSessionName == "Grid polish" && model.newSessionPrompt == "Tidy the gallery grid spacing")
        #expect(model.newSessionAgent == .codex && model.newSessionProjectPath == Self.path)
        // The folder's trust is read again, and the panel shows its permissions.
        #expect(model.newSessionStep == .permissions && model.newSessionTrust?.isReading == true)
        // A failure with another reason keeps the step.
        model.goToNewSessionStep(.prompt)
        model.submitNewSession()
        model.apply(.failure(HostError(
            .failed, message: "could not start session: The agent did not answer in time.",
            subject: HostErrorSubject(request: RequestName.startSession, path: Self.path), reason: .agentFailed)))
        #expect(model.newSessionStep == .prompt && model.newSessionStartFailure == "could not start session: The agent did not answer in time.")
        #expect(model.selection.sessionId == nil || model.selection.sessionId != "s-new")
    }

    @Test func aStartedSessionClosesThePanelAndOpensOnlyThen() {
        let model = model()
        composing(model, mode: .rules)
        model.submitNewSession()
        let session = SessionInfo(
            id: "s-new", name: "atelier-s-new", projectPath: Self.path, status: .working, lastActivity: Fixtures.now, task: nil, agent: .codex)
        model.apply(.event(seq: 2, .sessionUpdated(session)))
        // Listed, but not opened before the host says it started.
        #expect(model.selection.sessionId != "s-new" && model.isComposingSession)
        model.apply(.sessionStarted(sessionId: "s-new", projectPath: Self.path))
        #expect(!model.isComposingSession && model.selection.sessionId == "s-new")
        #expect(model.newSessionPrompt.isEmpty && model.newSessionStartFailure == nil)
        // An answer for a start the panel no longer waits for opens nothing more.
        model.apply(.sessionStarted(sessionId: "s-other", projectPath: Self.path))
        #expect(model.selection.sessionId == "s-new")
        // Nor does one that comes too long after its start.
        model.awaitingStart = (Self.path, Fixtures.now.addingTimeInterval(-AppModel.startOpenWindow - 1))
        model.apply(.sessionStarted(sessionId: "s-late", projectPath: Self.path))
        #expect(model.selection.sessionId == "s-new" && model.awaitingStart == nil)
    }

    @Test func aStartWhoseTouchIDIsDeclinedIsNotPending() async {
        let model = model()
        let signer = FakePresenceSigner()
        signer.declines = true
        model.presenceSigner = signer
        composing(model)
        model.apply(Self.trust(.trusted))
        model.submitNewSession()
        await confirmed(model)
        #expect(starts.isEmpty && !model.newSessionStarting && model.isComposingSession)
    }

    @Test func aDroppedLinkEndsTheWaitAndSaysSo() {
        let idle = model()
        composing(idle)
        idle.apply(.reconnecting(attempt: 1))
        #expect(idle.newSessionStartFailure == nil && idle.folderTrust.isEmpty)
        let model = model()
        composing(model, mode: .rules)
        model.submitNewSession()
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.newSessionStarting && model.newSessionStartFailure == AppModel.startLinkLost)
        #expect(model.folderTrust.isEmpty)
        model.apply(.connected)
        model.chooseAgent(.codex)
        #expect(model.isComposingSession)
    }

    // MARK: Resume

    func resuming(_ model: AppModel, mode: PermissionMode) {
        model.beginResume(projectPath: Self.path)
        model.apply(.conversations(projectPath: Self.path, items: AgentFixtures.conversations))
        model.choosePermissionMode(mode)
        // The newest is highlighted first: the Codex one.
        model.goToNewSessionStep(.conversation)
    }

    /// The owner's case: resuming a Codex conversation in a folder Codex does not trust, with
    /// each mode. Every mode resumes except Allow everything, which waits for the trust.
    @Test(arguments: PermissionMode.allCases)
    func resumingInAnUntrustedFolder(_ mode: PermissionMode) {
        let model = model()
        resuming(model, mode: mode)
        #expect(model.newSessionConversation?.id == Self.codexConversation)
        #expect(sent.all.contains(.readFolderTrust(agent: .codex, projectPath: Self.path)))
        model.apply(Self.trust(.untrusted))
        model.submitNewSession()
        if mode == .bypass {
            #expect(starts.isEmpty && model.newSessionBypassBlock == .untrusted && model.newSessionStep == .permissions)
        } else {
            #expect(starts == [.resumeConversation(
                projectPath: Self.path, agent: .codex, conversationId: Self.codexConversation, permissionMode: mode)])
            #expect(model.newSessionStarting && model.isComposingSession)
        }
    }

    @Test func aFailedResumeKeepsTheConversationChosen() {
        let model = model()
        resuming(model, mode: .rules)
        model.submitNewSession()
        model.apply(.failure(HostError(
            .failed, message: "could not resume the conversation: The agent did not answer in time.",
            subject: HostErrorSubject(request: RequestName.resumeConversation, path: Self.path), reason: .agentFailed)))
        #expect(model.isComposingSession && model.newSessionMode == .resume)
        #expect(model.newSessionConversation?.id == Self.codexConversation)
        #expect(model.newSessionStartFailure == "could not resume the conversation: The agent did not answer in time.")
        model.setNewSessionMode(.start)
        #expect(model.newSessionStartFailure == nil)
    }

    // MARK: Older hosts

    @Test func anOlderHostIsNotAskedAndThePanelClosesAsBefore() {
        let model = model(features: [.structuredSessions, .structuredErrors])
        composing(model)
        #expect(!sent.all.contains { if case .readFolderTrust = $0 { true } else { false } })
        #expect(model.newSessionBypassBlock == nil)
        model.submitNewSession()
        #expect(starts.count == 1 && !model.isComposingSession && !model.newSessionStarting)
        let session = SessionInfo(
            id: "s-old", name: "atelier-s-old", projectPath: Self.path, status: .working, lastActivity: Fixtures.now, task: nil, agent: .codex)
        model.apply(.event(seq: 2, .sessionUpdated(session)))
        #expect(model.selection.sessionId == "s-old")
        // Its failure is a toast, with whatever words it sends.
        model.apply(.failure(HostError(.failed, message: "could not start session", subject: HostErrorSubject(request: RequestName.startSession, path: Self.path))))
        #expect(model.toast?.message == "could not start session")
    }
}
