import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// S10: a control of one session the supervisor proposed. The click sends the app's own
/// request for it once, after checking the session's state again.
@MainActor
enum SessionControlFixtures {
    static let working = "s-ctl-work", idle = "s-ctl-idle", interrupted = "s-ctl-int", terminal = "s-ctl-term", tmux = "s-ctl-tmux"
    static let busy = "s-ctl-busy"

    static func session(
        _ id: String, _ status: SessionStatus, drive: SessionDrive? = .structured, tasks: [BackgroundTaskInfo]? = nil,
        context: Double? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: id, name: "atelier-" + id, projectPath: "/Users/me/code/atelier", status: status, lastActivity: Fixtures.ago(60),
            task: "Fix the login", agent: .claude, model: "sonnet", contextUsedPercent: context, backgroundTasks: tasks,
            title: "Login fix", drive: drive)
    }

    static let tasks = [
        BackgroundTaskInfo(id: "t1", kind: .shell, summary: "npm run dev"),
        BackgroundTaskInfo(id: "t2", kind: .agent, summary: "Explore the cache\u{202E}"),
        BackgroundTaskInfo(id: "t3", kind: .unknown, summary: ""),
    ]

    static let sessions = [
        session(working, .working, tasks: tasks, context: 62), session(idle, .idle), session(interrupted, .interrupted),
        session(terminal, .working, drive: .terminal), session(tmux, .working, drive: nil), session(busy, .waitingOnMe),
    ]

    /// Connected, the sessions listed, Claude's models known; `idle` runs Sonnet at medium effort.
    static func model(sent: SentMessages) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        model.apply(.agentInventory(AgentFixtures.both))
        for id in [idle, busy] {
            model.apply(.sessionLifecycle(AgentFixtures.lifecycle(id, model: "sonnet", effort: "medium")))
        }
        model.onSend = { sent.record($0) }
        return model
    }

    static func message(_ n: Int, _ session: String, _ control: SessionControl, reason: String = "It is stuck.") -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(700 + n), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "Here.", at: Fixtures.ago(30),
            ideaId: nil, action: .sessionControl(sessionId: session, control: control, reason: reason))
    }

    static func proposal(_ control: SessionControl, session: String) -> SessionControlProposalModel {
        SessionControlProposalModel(.sessionControl(sessionId: session, control: control, reason: "why"))!
    }
}

@MainActor
struct SessionControlCardTests {
    typealias F = SessionControlFixtures
    let sent = SentMessages()
    let model: AppModel

    init() {
        model = F.model(sent: sent)
    }

    /// Puts the proposal in the panel's thread and returns its message id.
    @discardableResult
    func post(_ n: Int, _ session: String, _ control: SessionControl) -> UUID {
        let message = F.message(n, session, control)
        model.apply(.threadMessage(message))
        return message.id
    }

    /// What one click on a fresh card sends, a stop's request id left out.
    func sentBy(_ control: SessionControl, session: String = F.working) -> [ClientMessage] {
        let sent = SentMessages()
        let model = F.model(sent: sent)
        let message = F.message(1, session, control)
        model.apply(.supervisorThread([message]))
        model.runProposedControl(messageId: message.id)
        // This host predates `runsProposedControls`: the client sends the control itself.
        return sent.all.map { message in
            guard case .runCommand(let id, let command, let proof, _) = message else { return message }
            return .runCommand(sessionId: id, command: command, proof: proof)
        }
    }

    @Test func eachControlSendsItsOneExistingRequest() {
        #expect(sentBy(.interrupt) == [.interrupt(sessionId: F.working)])
        #expect(sentBy(.compact(instructions: "keep the plan")) == [.runCommand(sessionId: F.working, command: .compact(instructions: "keep the plan"), proof: nil)])
        #expect(sentBy(.compact(instructions: nil), session: F.idle) == [.runCommand(sessionId: F.idle, command: .compact(instructions: nil), proof: nil)])
        #expect(sentBy(.setModel(model: "opus", effort: "high"), session: F.idle)
            == [.setSessionModel(sessionId: F.idle, model: "opus", effort: "high")])
        #expect(sentBy(.stopTask(id: "t1")) == [.runCommand(sessionId: F.working, command: .stopTask(id: "t1"), proof: nil)])
        #expect(sentBy(.resume, session: F.interrupted) == [.resumeSession(sessionId: F.interrupted)])
    }

    @Test func theClickGoesThroughTheSessionsOwnIntent() throws {
        let change = post(1, F.idle, .setModel(model: "opus", effort: nil))
        model.runProposedControl(messageId: change)
        // Marked as switching, as the composer's menu does.
        let row = try #require(model.sessionRows.first { $0.id == F.idle })
        #expect(model.lifecycle(for: row).isSwitching)
        let stop = post(2, F.working, .stopTask(id: "t1"))
        model.runProposedControl(messageId: stop)
        // The Agents view shows the stop as awaited; another card for it says so.
        #expect(model.agentsView.isAwaiting("t1", in: F.working))
        #expect(model.controlAvailability(F.proposal(.stopTask(id: "t1"), session: F.working)) == .done("Stopping…"))
        let interrupt = post(3, F.working, .interrupt)
        model.runProposedControl(messageId: interrupt)
        #expect(model.toast?.message.hasPrefix("Interrupt sent to ") == true)
    }

    @Test func aStaleCardSendsNothingAndSaysWhy() {
        #expect(model.controlAvailability(F.proposal(.interrupt, session: F.idle)) == .unavailable("The session is not working any more."))
        #expect(model.controlAvailability(F.proposal(.interrupt, session: F.busy)) == .ready)
        #expect(model.controlAvailability(F.proposal(.stopTask(id: "gone"), session: F.working)) == .unavailable("That task has finished."))
        #expect(model.controlAvailability(F.proposal(.setModel(model: "sonnet", effort: nil), session: F.idle)) == .done("Already on this model."))
        #expect(model.controlAvailability(F.proposal(.setModel(model: nil, effort: "medium"), session: F.idle))
            == .done("Already on this model and effort."))
        #expect(model.controlAvailability(F.proposal(.setModel(model: "gpt-9", effort: nil), session: F.idle))
            == .unavailable("That model is not offered for this session."))
        #expect(model.controlAvailability(F.proposal(.setModel(model: "haiku", effort: "high"), session: F.idle))
            == .unavailable("That effort is not offered for this model."))
        #expect(model.controlAvailability(F.proposal(.setModel(model: "opus", effort: nil), session: F.busy))
            == .unavailable("The session can't change its model now."))
        #expect(model.controlAvailability(F.proposal(.resume, session: F.working)) == .unavailable("The session is not interrupted any more."))
        #expect(model.controlAvailability(F.proposal(.compact(instructions: nil), session: F.tmux)) == .unavailable("This session can't be compacted."))
        #expect(model.controlAvailability(F.proposal(.interrupt, session: F.terminal)) == .unavailable("The session is open in a terminal."))
        #expect(model.controlAvailability(F.proposal(.resume, session: "ghost")) == .unavailable("The session has ended."))
        // A card whose session stopped working since it was proposed sends nothing.
        let staleId = post(1, F.working, .interrupt)
        let stopped = F.sessions.map { $0.id == F.working ? F.session(F.working, .idle) : $0 }
        model.apply(.event(seq: 2, .snapshot(sessions: stopped, pending: [])))
        model.runProposedControl(messageId: staleId)
        // An unknown message, too.
        model.runProposedControl(messageId: UUID())
        #expect(sent.all.isEmpty)
        // Offline, nothing is ready.
        model.apply(ConnectionState.reconnecting(attempt: 1))
        #expect(model.controlAvailability(F.proposal(.resume, session: F.interrupted)) == .unavailable("Not connected to the Studio."))
    }

    @Test func theStopTaskCardShowsTheHostsSummaryNotTheModels() {
        func detail(_ id: String) -> String? {
            SessionControlCard.detail(F.proposal(.stopTask(id: id), session: F.working), in: model)
        }
        #expect(detail("t1") == "Background shell task · npm run dev")
        #expect(detail("t2") == "Background agent task · Explore the cache")
        #expect(detail("t3") == "Background task")
        #expect(detail("gone") == "Background task gone")
        // The other facts come from the client's own state too.
        #expect(SessionControlCard.detail(F.proposal(.compact(instructions: nil), session: F.working), in: model) == "Context 62% used")
        #expect(SessionControlCard.detail(F.proposal(.compact(instructions: nil), session: F.idle), in: model) == nil)
        #expect(SessionControlCard.detail(F.proposal(.resume, session: F.interrupted), in: model) == "Last active 1m ago")
        #expect(SessionControlCard.detail(F.proposal(.resume, session: "ghost"), in: model) == nil)
        #expect(SessionControlCard.detail(F.proposal(.interrupt, session: F.working), in: model) == nil)
        #expect(SessionControlCard.detail(F.proposal(.setModel(model: "opus", effort: "high"), session: F.idle), in: model)
            == "Model Sonnet 5.5 → Opus 5.5 · effort medium → high")
        #expect(SessionControlCard.detail(F.proposal(.setModel(model: "opus", effort: nil), session: F.working), in: model)
            == "Model Sonnet 5.5 → Opus 5.5")
        #expect(SessionControlCard.buttonTitle(.interrupt) == "Interrupt session")
        #expect(SessionControlCard.buttonTitle(.compact(instructions: nil)) == "Compact")
        #expect(SessionControlCard.buttonTitle(.setModel(model: "a", effort: nil)) == "Change model")
        #expect(SessionControlCard.buttonTitle(.stopTask(id: "t")) == "Stop task")
        #expect(SessionControlCard.buttonTitle(.resume) == "Resume session")
    }

    @Test func longCompactInstructionsMustBeOpenedFirst() {
        let long = (1...40).map { "Keep step \($0)." }.joined(separator: "\n")
        let id = post(1, F.working, .compact(instructions: long))
        guard let proposal = model.controlProposal(id) else {
            Issue.record("no proposal")
            return
        }
        var gate = FullTextGate(long, intact: true, layout: .fits)
        #expect(!SessionControlCard.canRun(proposal, messageId: id, in: model, gate: gate))
        // The card's own gate is closed until "Show all": its click sends nothing.
        SessionControlCard(model: model, messageId: id, proposal: proposal).run()
        #expect(sent.all.isEmpty)
        gate.expand()
        #expect(SessionControlCard.canRun(proposal, messageId: id, in: model, gate: gate))
        #expect(!SessionControlCard.canRun(proposal, messageId: id, in: model, gate: FullTextGate(long, intact: true, layout: .overflows)))
        // Instructions a sanitizer limit changed are never sent.
        let cut = post(2, F.working, .compact(instructions: "ok\na" + String(repeating: "\u{0903}", count: 40)))
        let capped = model.controlProposal(cut)
        #expect(capped?.intact == false)
        model.runProposedControl(messageId: cut)
        #expect(sent.all.isEmpty)
    }

    @Test func aSecondClickSendsNothing() throws {
        let id = post(1, F.working, .interrupt)
        let proposal = try #require(model.controlProposal(id))
        let card = SessionControlCard(model: model, messageId: id, proposal: proposal)
        #expect(SessionControlCard.state(proposal, messageId: id, in: model) == .ready)
        card.run()
        card.run()
        model.runProposedControl(messageId: id)
        #expect(sent.all == [.interrupt(sessionId: F.working)])
        #expect(SessionControlCard.state(proposal, messageId: id, in: model) == .done("Sent"))
        #expect(!SessionControlCard.canRun(proposal, messageId: id, in: model, gate: nil))
        // A card drawn for another proposal than the message now holds sends nothing.
        let other = post(2, F.working, .interrupt)
        SessionControlCard(model: model, messageId: other, proposal: F.proposal(.interrupt, session: F.busy)).run()
        #expect(sent.all.count == 1)
    }

    /// A host that runs proposed controls gets only the claim; it runs the control. Its refusal
    /// (claimed elsewhere, or the control refused) lets the card follow the host's record again.
    @Test func aCurrentHostGetsOnlyTheClaim() throws {
        model.apply(hostFeatures: [.runsProposedControls])
        let id = post(1, F.working, .interrupt)
        model.runProposedControl(messageId: id)
        model.runProposedControl(messageId: id)
        #expect(sent.all == [.recordProposalControl(messageId: id, projectPath: ThreadMessage.globalThread)])
        let proposal = try #require(model.controlProposal(id))
        #expect(SessionControlCard.state(proposal, messageId: id, in: model) == .done("Sent"))
        let subject = ClientMessage.recordProposalControl(messageId: id, projectPath: ThreadMessage.globalThread).errorSubject
        model.apply(.failure(HostError(.failed, message: "that session is busy", subject: subject)))
        #expect(SessionControlCard.state(proposal, messageId: id, in: model) == .ready)
    }

    /// A claim shows what the control's own intent shows (switching, stopping), carries a
    /// stop's request id, and is undone when the host refuses it.
    @Test func aClaimShowsTheControlAndARefusalUndoesIt() throws {
        model.apply(hostFeatures: [.runsProposedControls])
        let change = post(1, F.idle, .setModel(model: "opus", effort: nil))
        model.runProposedControl(messageId: change)
        let row = try #require(model.sessionRows.first { $0.id == F.idle })
        #expect(model.lifecycle(for: row).isSwitching)
        let stop = post(2, F.working, .stopTask(id: "t1"))
        model.runProposedControl(messageId: stop)
        #expect(model.agentsView.isAwaiting("t1", in: F.working))
        guard case .recordProposalControl(stop, ThreadMessage.globalThread, nil, let requestId?)? = sent.all.last else {
            Issue.record("expected a claim with a request id, got \(sent.all)")
            return
        }
        #expect(model.agentsView.pending[F.working]?.first?.requestId == requestId)
        for id in [change, stop] {
            let subject = ClientMessage.recordProposalControl(messageId: id, projectPath: ThreadMessage.globalThread).errorSubject
            model.apply(.failure(HostError(.failed, message: "that session is busy", subject: subject)))
        }
        #expect(!model.lifecycle(for: row).isSwitching)
        #expect(!model.agentsView.isAwaiting("t1", in: F.working))
        // A refusal for a message no longer listed only frees the card.
        model.controlClaimFailed(UUID(), "gone")
        // The other controls show nothing of their own.
        let interrupt = post(3, F.working, .interrupt)
        model.runProposedControl(messageId: interrupt)
        model.controlClaimFailed(interrupt, "no")
        #expect(SessionControlCard.state(F.proposal(.interrupt, session: F.working), messageId: interrupt, in: model) == .ready)
    }

    /// A control whose own request signs a statement signs the claim with it, through the same
    /// path; declined, nothing is sent and the card can be pressed again.
    @Test(.timeLimit(.minutes(15))) func aClaimIsSignedLikeTheControlsOwnRequest() async throws {
        #expect(model.controlStatement(F.proposal(.compact(instructions: nil), session: F.working)) == nil)
        #expect(model.controlStatement(F.proposal(.stopTask(id: "t1"), session: F.working)) == nil)
        #expect(model.controlStatement(F.proposal(.resume, session: F.interrupted)) == nil)
        // A session that does not ask first is resumed with the `resume` proof, as `resume(sessionId:)` signs it.
        let wide = SessionInfo(
            id: "s-wide", name: "mc-atelier-s-wide", projectPath: "/Users/someone/code/atelier", status: .interrupted,
            lastActivity: Date(timeIntervalSince1970: 1), task: nil, agent: .claude, permissionMode: .acceptEdits)
        model.apply(.event(seq: 900, .sessionUpdated(wide)))
        #expect(model.controlStatement(F.proposal(.resume, session: "s-wide")) == .resume(sessionId: "s-wide", mode: .acceptEdits))
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        let id = post(1, F.working, .compact(instructions: nil))
        let proposal = try #require(model.controlProposal(id))
        let statement = PresenceStatement.command(sessionId: F.working, command: .compact(instructions: nil))
        signer.declines = true
        model.controlledProposals.insert(id)
        model.claim(proposal, messageId: id, thread: ThreadMessage.globalThread, signing: statement)
        await model.confirmationsSettled()
        #expect(!model.controlledProposals.contains(id))
        #expect(sent.all.isEmpty)
        signer.declines = false
        model.claim(proposal, messageId: id, thread: ThreadMessage.globalThread, signing: statement)
        await model.confirmationsSettled()
        guard case .recordProposalControl(id, ThreadMessage.globalThread, let proof?, nil)? = sent.all.last else {
            Issue.record("expected a signed claim, got \(sent.all)")
            return
        }
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(signer.signed == [statement, statement])
    }

    /// "Once" is the host's: a card it recorded as sent stays sent after a relaunch, on another
    /// client and after a reconnect, in the panel and in a project's thread.
    @Test func theHostRecordsTheCardAsSent() throws {
        let message = F.message(1, F.working, .interrupt)
        let recorded = message.with(started: ProposalStart(sessionId: F.working, at: Fixtures.ago(5)))
        // Another client, or this one relaunched: the thread arrives with the record.
        model.apply(.supervisorThread([recorded]))
        let proposal = try #require(model.controlProposal(message.id))
        #expect(proposal.sent)
        #expect(SessionControlCard.state(proposal, messageId: message.id, in: model) == .done("Sent"))
        model.runProposedControl(messageId: message.id)
        #expect(sent.all.isEmpty)
        // A live push of the record turns an open card into "Sent" too.
        let fresh = F.message(2, F.working, .interrupt)
        model.apply(.threadMessage(fresh))
        #expect(model.controlProposal(fresh.id)?.sent == false)
        model.apply(.threadMessage(fresh.with(started: ProposalStart(sessionId: F.working, at: Fixtures.ago(1)))))
        #expect(model.controlProposal(fresh.id)?.sent == true)
        // A project's thread carries it the same way, and the click names that thread.
        let page = Models.projectPage(state: ProjectFixtures.state(ideas: [], thread: []))
        let pageSent = SentMessages()
        page.onSend = { pageSent.record($0) }
        page.apply(hostFeatures: [.runsProposedControls])
        let session = try #require(page.projectPageSessions.first { $0.status == .waitingOnMe || $0.status == .working })
        let control = LogoFixtures.proposal(61, .sessionControl(sessionId: session.id, control: .interrupt, reason: ""))
        page.apply(.threadMessage(control))
        page.runProposedControl(messageId: control.id)
        #expect(pageSent.all.first == .recordProposalControl(messageId: control.id, projectPath: ProjectFixtures.path))
        page.apply(.threadMessage(control.with(started: ProposalStart(sessionId: session.id, at: Fixtures.ago(1)))))
        #expect(page.controlProposal(control.id)?.sent == true)
    }

    @Test func aProjectThreadsProposalIsFoundToo() throws {
        let model = Models.projectPage(state: ProjectFixtures.state(ideas: [], thread: []))
        let session = try #require(model.projectPageSessions.first).id
        let message = LogoFixtures.proposal(60, .sessionControl(sessionId: session, control: .resume, reason: ""))
        model.apply(.threadMessage(message))
        #expect(model.controlProposal(message.id)?.control == .resume)
        #expect(model.controlProposal(UUID()) == nil)
    }
}

/// The card in each state, in both appearances.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SessionControlCardSnapshotTests {
    typealias F = SessionControlFixtures

    @Test func theCardInEachState() {
        let model = F.model(sent: SentMessages())
        let messages = [
            F.message(1, F.working, .interrupt), F.message(2, F.idle, .interrupt), F.message(3, F.working, .stopTask(id: "t1")),
            F.message(4, F.idle, .setModel(model: "opus", effort: "high")), F.message(5, F.idle, .setModel(model: "sonnet", effort: nil)),
            F.message(6, F.working, .compact(instructions: (1...12).map { "Keep step \($0)." }.joined(separator: "\n"))),
            F.message(7, F.interrupted, .resume),
        ]
        model.apply(.supervisorThread(messages))
        model.runProposedControl(messageId: messages[6].id)
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(model.supervisorPanel.thread) { message in
                    ThreadActionCards(model: model, messageId: message.id, proposals: message.actions, surface: .panel)
                }
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 1_400), named: "session-control")
    }
}
