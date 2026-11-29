import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// OLD3: a current host's errors name their request, session, path or item. Each handler
/// acts only on errors meant for it; an unrelated error never reverts a chip or a timeline,
/// whatever its text says. An older host's plain errors still go through the text matching.
@MainActor
struct HostErrorRoutingUITests {
    static let id = ModeCycleTests.id
    static let other = "s-7f3a"
    let sent = SentMessages()
    let clock = TestClock()

    func makeModel() -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.event(seq: 2, .sessionUpdated(ModeCycleTests.session(.rules))))
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .acceptEdits, .plan])))
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .acceptEdits, .plan], sessionId: Self.other)))
        return model
    }

    func failure(
        _ code: HostErrorCode = .refused, _ message: String = "refused", request: String? = nil,
        sessionId: String? = nil, path: String? = nil, itemId: String? = nil
    ) -> ServerMessage {
        .failure(HostError(code, message: message, subject: HostErrorSubject(
            request: request, sessionId: sessionId, path: path, itemId: itemId)))
    }

    /// A decision applied more narrowly than asked ("this time only") is a notice, not an error.
    @Test func aNarrowedApprovalIsAnInfoToast() {
        let model = makeModel()
        model.apply(failure(.unsupported, "Allowed this time only.", request: RequestName.decide))
        #expect(model.toast?.message == "Allowed this time only.")
        #expect(model.toast?.kind == .info)
        model.apply(failure(.refused, "refused", request: RequestName.decide))
        #expect(model.toast?.kind == .error)
    }

    // MARK: Mode chips

    @Test func aRefusedSwitchRevertsOnlyItsOwnSessionsChip() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        model.cycleMode(sessionId: Self.other)
        model.apply(failure(request: RequestName.setSessionMode, sessionId: Self.id))
        #expect(model.permissionMode(for: Self.id) == .rules)
        #expect(model.permissionMode(for: Self.other) == .acceptEdits)
        #expect(model.toast?.message == "refused")
    }

    @Test func anUnrelatedErrorNamingTheSessionRevertsNothing() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        // Its text names the session, and so does its subject, but it answers another request.
        model.apply(failure(.failed, "listing failed for \(Self.id)", request: "listChanges", sessionId: Self.id))
        model.apply(failure(.failed, "mode change refused for \(Self.id)"))
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
        // A refused switch that names no session reverts none (the window does).
        model.apply(failure(request: RequestName.setSessionMode))
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
    }

    @Test func anOlderHostsTextStillRevertsTheNamedChip() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        model.apply(.error("mode change refused for \(Self.id)"))
        #expect(model.permissionMode(for: Self.id) == .rules)
    }

    // MARK: Timelines

    @Test func aTimelineErrorMarksItsOwnSessionUnavailableWithoutAToast() {
        let model = makeModel()
        model.show(.sessions)
        model.select(session: Self.id)
        #expect(model.selectedTimeline?.state == .loading)
        // Another session's timeline error leaves this one waiting.
        model.apply(failure(.unavailable, "timeline not available", request: RequestName.watchTimeline, sessionId: Self.other))
        #expect(model.selectedTimeline?.state == .loading)
        // An unrelated error whose text looks like a timeline error is a toast, nothing more.
        model.apply(failure(.failed, "timeline not available", request: "listChanges", sessionId: Self.id))
        #expect(model.selectedTimeline?.state == .loading)
        #expect(model.toast != nil)
        model.dismissToast()
        model.apply(failure(.unavailable, "timeline not available", request: RequestName.watchTimeline, sessionId: Self.id))
        #expect(model.selectedTimeline?.state == .unavailable("timeline not available"))
        model.apply(failure(.unavailable, "timeline not available", request: RequestName.unwatchTimeline))
        #expect(model.toast == nil)
    }

    @Test func anOlderHostsTimelineErrorStillReachesTheWatchedSession() {
        let model = makeModel()
        model.show(.sessions)
        model.select(session: Self.id)
        model.apply(.error("timeline not available"))
        #expect(model.selectedTimeline?.state == .unavailable("timeline not available"))
        #expect(model.toast == nil)
    }

    // MARK: Sessions that went

    @Test func anUnknownSessionThatWentIsQuietAndALiveOneIsNot() {
        let model = makeModel()
        model.noteGone([Self.other])
        model.sendScoped(.listArtifacts(sessionId: Self.id))
        model.apply(failure(.unknownSession, "unknown session", request: "listArtifacts", sessionId: Self.other))
        #expect(model.toast == nil)
        model.apply(failure(.unknownSession, "unknown session", request: "listArtifacts", sessionId: Self.id))
        #expect(model.toast?.message == "unknown session")
        model.dismissToast()
        model.apply(failure(.storeFailure, "store failure", request: "listArtifacts", sessionId: Self.other))
        #expect(model.toast != nil)
    }

    @Test func aQuietErrorTakesItsRememberedRequest() {
        let model = makeModel()
        model.sendScoped(.listArtifacts(sessionId: Self.other))
        model.noteGone([Self.other])
        model.apply(failure(.unknownSession, "unknown session", request: "listArtifacts", sessionId: Self.other))
        #expect(model.toast == nil)
        #expect(!model.sessionRequests.contains(Self.other))
    }

    // MARK: Agents

    @Test func aModelSwitchOrRestartErrorEndsOnlyItsOwnWait() {
        let model = makeModel()
        let change = ModelChange(model: "m", effort: nil)
        model.agents.markSwitching(Self.id, change)
        model.agents.markSwitching(Self.other, change)
        model.agents.markRestarting(Self.id)
        model.agents.markRestarting(Self.other)
        model.agents.markLoadingConversations("/a")
        model.agents.markLoadingConversations("/b")
        model.apply(failure(request: "listChanges", sessionId: Self.id))
        #expect(model.agents.switching.count == 2 && model.agents.restarting.count == 2)
        model.apply(failure(request: RequestName.setSessionModel, sessionId: Self.id))
        model.apply(failure(request: RequestName.restartSession, sessionId: Self.other))
        model.apply(failure(request: RequestName.listConversations, path: "/a"))
        #expect(model.agents.switching.keys.sorted() == [Self.other])
        #expect(model.agents.restarting == [Self.id])
        #expect(model.agents.loadingConversations == ["/b"])
        // No session or path named: nothing ends.
        model.apply(failure(request: RequestName.setSessionModel))
        model.apply(failure(request: RequestName.restartSession))
        model.apply(failure(request: RequestName.listConversations))
        #expect(model.agents.switching.count == 1 && model.agents.restarting.count == 1)
        #expect(model.agents.loadingConversations.count == 1)
    }

    @Test func aSignInErrorEndsOnlyThatAgentsSignIn() {
        let model = makeModel()
        model.agents.startLogin(.codex, origin: .settings)
        model.apply(failure(request: RequestName.beginLogin, itemId: "claude"))
        model.apply(failure(request: "listAgents"))
        #expect(model.agents.login?.phase == .starting)
        model.apply(failure(request: RequestName.beginLogin, itemId: "codex"))
        #expect(model.agents.login?.phase == .failed("The host refused the sign-in."))
        model.agents.startLogin(.claude, origin: .settings)
        model.agents.markTerminalOpening()
        model.apply(failure(request: RequestName.openSignInTerminal, itemId: "claude"))
        #expect(model.agents.login?.phase == .failed("The host refused the sign-in."))
        // A flow past the waiting phases is left as it is.
        model.apply(failure(request: RequestName.openSignInTerminal, itemId: "claude"))
        #expect(model.agents.login?.phase == .failed("The host refused the sign-in."))
    }

    /// Z0 I-4: an update the host refused (a laptop's proof that did not fit) frees its button.
    @Test func anUpdateErrorEndsOnlyThatAgentsUpdate() {
        let model = makeModel()
        model.agents.markUpdating(.codex)
        model.agents.markUpdating(.claude)
        model.apply(failure(request: RequestName.updateAgent, itemId: "codex"))
        model.apply(failure(request: RequestName.updateAgent, itemId: "nobody"))
        model.apply(failure(request: RequestName.updateAgent))
        #expect(model.agents.updates[.codex] == nil)
        #expect(model.agents.updates[.claude]?.phase == .started)
        // One that has begun is told by its own progress, not by an error.
        model.apply(.agentUpdate(agent: .claude, phase: .succeeded, message: nil))
        model.apply(failure(request: RequestName.updateAgent, itemId: "claude"))
        #expect(model.agents.updates[.claude]?.phase == .succeeded)
    }

    // MARK: Commands

    @Test func aCommandErrorEndsOnlyItsOwnPanelRefresh() {
        let model = makeModel()
        model.show(.sessions)
        model.select(session: Self.id)
        model.open(.context, sessionId: Self.id)
        model.open(.usage, sessionId: Self.id)
        model.open(.usage, sessionId: Self.other)
        model.apply(failure(request: "listChanges", sessionId: Self.id))
        model.apply(failure(request: RequestName.runCommand, sessionId: Self.id, itemId: "usage"))
        #expect(model.panels.state(.context, sessionId: Self.id).isRefreshing)
        #expect(model.panels.state(.usage, sessionId: Self.id).failure == AppModel.hostErrorMessage)
        #expect(model.panels.state(.usage, sessionId: Self.other).isRefreshing)
        // A command error naming no command ends every refresh of its session only.
        model.apply(failure(request: RequestName.runCommand, sessionId: Self.id))
        #expect(model.panels.state(.context, sessionId: Self.id).failure == AppModel.hostErrorMessage)
        #expect(model.panels.state(.usage, sessionId: Self.other).isRefreshing)
        // Naming no session ends nothing.
        model.apply(failure(request: RequestName.runCommand))
        #expect(model.panels.state(.usage, sessionId: Self.other).isRefreshing)
    }

    @Test func aSignInPageFailsOnlyOnItsOwnCommand() {
        let model = makeModel()
        let codex = "s-21c9"
        model.panels = model.panels.with(signIn: McpSignIn(server: "x", page: .waiting, sentAt: clock.date), sessionId: codex)
        model.apply(failure(request: RequestName.runCommand, sessionId: codex, itemId: "context"))
        #expect(model.panels.signIn(sessionId: codex)?.page == .waiting)
        model.apply(failure(request: RequestName.runCommand, sessionId: codex, itemId: "mcpLogin"))
        #expect(model.panels.signIn(sessionId: codex)?.page == .failed(AppModel.hostErrorMessage))
    }

    @Test func aTerminalErrorEndsOnlyItsSessionsFlight() {
        let model = makeModel()
        let flight = HandoffFlight(target: .terminal, sentAt: clock.date)
        model.terminalFlights = [Self.id: flight, Self.other: flight]
        model.apply(failure(request: RequestName.runCommand, sessionId: Self.id, itemId: "context"))
        model.apply(failure(request: RequestName.openInTerminal, sessionId: Self.id))
        #expect(model.terminalFlights.keys.sorted() == [Self.other])
        model.apply(failure(request: RequestName.returnFromTerminal, sessionId: Self.id))
        model.apply(failure(request: RequestName.returnFromTerminal, sessionId: Self.other))
        #expect(model.terminalFlights.isEmpty)
    }

    // MARK: Supervisor, logos, project sources

    @Test func onlyTheSupervisorsAnswerEndsItsWait() {
        let model = makeModel()
        model.supervisorPanel.isAwaitingReply = true
        model.apply(failure(request: "listChanges", sessionId: Self.id))
        model.apply(failure(.failed, "supervisor: boom", path: "/p"))
        #expect(model.supervisorPanel.isAwaitingReply)
        model.apply(failure(.failed, "supervisor: boom", request: RequestName.sendSupervisorMessage))
        #expect(!model.supervisorPanel.isAwaitingReply)
    }

    @Test func aMissingLogoFreesItsFetchWithoutAToast() {
        let model = makeModel()
        let logos = (0..<2).map { LogoFixtures.logo("/p/\($0)", seed: $0 + 1) }
        model.apply(.projects(logos.map { ProjectInfo(name: "p", path: $0.projectPath, logoHash: $0.hash) }))
        #expect(model.logos.inFlight == logos.map(\.projectPath))
        model.apply(failure(.notFound, "the project has no logo: /p/1", request: RequestName.fetchProjectLogo, path: "/p/1"))
        #expect(model.logos.inFlight == ["/p/0"])
        #expect(model.logos.failed == [logos[1].hash])
        #expect(model.toast == nil)
        // Another refusal frees its fetch too, and shows.
        model.apply(failure(.unknownProject, "unknown project", request: RequestName.fetchProjectLogo, path: "/p/0"))
        #expect(model.logos.inFlight.isEmpty)
        #expect(model.toast?.message == "unknown project")
        // One with no fetch out frees nothing.
        model.apply(failure(.notFound, "no logo", request: RequestName.fetchProjectLogo, path: "/elsewhere"))
        model.apply(failure(.notFound, "no logo", request: RequestName.fetchProjectLogo))
        #expect(model.logos.failed.count == 2)
    }

    @Test func onlyASourceRequestsErrorEndsTheAdd() {
        let model = makeModel()
        let sources = model.projectSources
        sources.addingProject = "/p"
        model.apply(failure(.failed, "boom", request: "listChanges", sessionId: Self.id))
        #expect(sources.addingProject == "/p")
        model.dismissToast()
        model.apply(failure(.refused, "That folder is already a project source.", request: RequestName.addProjectSource, path: "/p"))
        #expect(sources.addingProject == nil)
        #expect(sources.projectError == "That folder is already a project source.")
        #expect(model.toast == nil)
        // With nothing in flight it is a toast.
        model.apply(failure(.refused, "no", request: RequestName.removeProjectSource, path: "/p"))
        #expect(model.toast?.message == "no")
    }

    @Test func anErrorWithNoSubjectIsOnlyAToast() {
        let model = makeModel()
        model.cycleMode(sessionId: Self.id)
        model.supervisorPanel.isAwaitingReply = true
        model.apply(.failure(HostError(.busy, message: "too many requests\u{1B}[31m\nnow")))
        #expect(model.permissionMode(for: Self.id) == .acceptEdits)
        #expect(model.supervisorPanel.isAwaitingReply)
        #expect(model.toast?.message == "too many requests now")
    }
}
