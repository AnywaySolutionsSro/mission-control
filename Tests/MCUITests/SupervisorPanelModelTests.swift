import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The supervisor panel's model: what it attaches about the screen, and what it sends.
@MainActor
struct SupervisorContextBuilderTests {
    typealias B = SupervisorContextBuilder

    static func secret(_ detail: String = "cat ~/.ssh/id_rsa", rule: String? = SupervisorContext.sensitiveRuleReason)
        -> DecisionRecord
    {
        DecisionRecord(
            id: Fixtures.id(77), sessionId: "s-7f3a", requestId: "r-77", toolName: "Bash",
            headline: "atelier · Bash: read a key", detail: detail, status: .pending, decidedBy: nil, reason: nil,
            createdAt: Fixtures.now, decidedAt: nil, ruleReason: rule)
    }

    @Test func aDecisionCarriesItsCommandUnlessItTouchesSecrets() {
        let record = Fixtures.decisions[0]
        let session = Fixtures.sessions[0]
        let plain = B.decision(record, session: session)
        #expect(plain.area == .inbox && plain.decisionId == record.id && plain.sessionId == "s-7f3a")
        #expect(plain.projectPath == session.projectPath && plain.item == "Push to main")
        #expect(plain.excerpt.contains("Command:\ngit push origin main"))
        #expect(plain.excerpt.contains("Session: Ship the gallery grid in atelier"))
        #expect(plain.excerpt.contains("Rule: none"))

        let taskless = Fixtures.session("s-7f3a", project: "atelier", status: .idle, age: 0, task: nil)
        #expect(B.decision(record, session: taskless).excerpt.contains("Session: atelier-7f3a in atelier"))
        let secret = B.decision(Self.secret(), session: nil)
        #expect(!secret.excerpt.contains("id_rsa\n") && !secret.excerpt.contains("Command:"))
        #expect(secret.excerpt.contains(B.withheld))
        #expect(secret.excerpt.contains("Headline: Bash\n") && secret.item == "Bash")
        #expect(!secret.excerpt.contains("read a key"))
        let attached = B.decision(Self.secret(), session: Fixtures.sessions[0])
        #expect(attached.item == "\(CardText.projectName(Fixtures.sessions[0].projectPath)) · Bash")
        #expect(secret.excerpt.contains("Rule: read of sensitive path"))
        #expect(secret.projectPath == nil)
        // No rule said so, but the command names a credential.
        let token = B.decision(Self.secret("export GITHUB_TOKEN=ghp_abc", rule: nil), session: nil)
        #expect(!token.excerpt.contains("ghp_abc"))

        let cut = DecisionRecord(
            id: Fixtures.id(78), sessionId: "s", requestId: "r", toolName: "Bash", headline: "h", detail: "ls",
            status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.now, decidedAt: nil, detailTruncated: true)
        #expect(B.decision(cut, session: nil).excerpt.hasSuffix("(The host cut this command: it is longer than shown.)"))
    }

    @Test func theInboxAndTheDecidedListNeverCarryASecretCommand() {
        // The host builds a Bash headline as "<project> · Bash: <command>".
        let pending = DecisionRecord(
            id: Fixtures.id(79), sessionId: "s", requestId: "r", toolName: "Bash", headline: "demo · Bash: cat ~/.ssh/id_rsa",
            detail: "cat ~/.ssh/id_rsa", status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.now, decidedAt: nil)
        let inbox = B.inbox(pending: [pending, Fixtures.decisions[0]])
        #expect(inbox.excerpt.contains("\n- Bash\n") && !inbox.excerpt.contains("id_rsa"))
        #expect(inbox.excerpt.contains("- " + Fixtures.decisions[0].headline))
        let denied = DecisionRecord(
            id: Fixtures.id(80), sessionId: "s", requestId: "r", toolName: "Bash",
            headline: "demo · Bash: curl https://bot:hunter2@example.com", detail: "curl https://bot:hunter2@example.com",
            status: .denied, decidedBy: .user, reason: nil, createdAt: Fixtures.now, decidedAt: Fixtures.now)
        let decided = B.decided([denied])
        #expect(decided.excerpt.hasSuffix("- denied by you: Bash") && !decided.excerpt.contains("hunter2"))
    }

        @Test func areasWithoutAnItem() {
        let inbox = B.inbox(pending: Fixtures.decisions)
        #expect(inbox.item == "3 waiting" && inbox.excerpt.contains("- Push to main"))
        let decided = B.decided(Fixtures.decided)
        #expect(decided.area == .decided && decided.item == "last 3")
        #expect(decided.excerpt.contains("- allowed by rule read-only: Read docs/pairing.md"))
        #expect(decided.excerpt.contains("- denied by rule no-delete: Delete build cache"))
        #expect(B.decider(.user) == "you")
        #expect(B.decider(nil) == "nobody (expired)")
        #expect(B.decider(.phone) == "you, from your phone")
        let sessions = B.sessions(Fixtures.sessions)
        #expect(sessions.item == "5 sessions" && sessions.excerpt.contains("- docs-site-9b10 · working · docs-site"))
    }

    @Test func aSessionCarriesItsLatestTurnsAndPlanSanitized() throws {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan + TimelineFixtures.hostile, reset: true))
        let store = try #require(model.timelines["s-9b10"])
        let info = try #require(model.sessions.first { $0.id == "s-9b10" })
        let context = B.session(info, rows: store.visibleRows, plan: store.now.steps)
        #expect(context.area == .sessions && context.sessionId == "s-9b10" && context.item == "docs-site-9b10")
        #expect(context.excerpt.contains("Plan:\n- ["))
        #expect(context.excerpt.contains("Model: unknown") && context.excerpt.contains("Task: Rewrite the pairing guide"))
        #expect(!context.excerpt.contains("\u{1B}") && !context.excerpt.contains("\u{202E}") && !context.excerpt.contains("\u{200B}"))
        #expect(context.excerpt.contains("tools: Bash"))
        #expect(context.byteCount <= SupervisorContext.maxBytes)
        let huge = context.excerpt.split(separator: "\n").map(\.utf8.count).max() ?? 0
        #expect(huge <= B.Limits.turnBytes + 20)
        let bare = B.session(Fixtures.session("s-1", project: "p", status: .idle, age: 0, task: nil), rows: [], plan: [])
        #expect(bare.excerpt.contains("Task: none") && !bare.excerpt.contains("Plan:"))
    }

    @Test func projectAndDashboard() {
        let project = B.project(path: "/p/x", name: "x", summary: "**Fine**", ideas: ["Add tests"])
        #expect(project.area == .project && project.projectPath == "/p/x")
        #expect(project.excerpt == "Project: x\nSummary:\n**Fine**\nIdeas on the page:\n- Add tests")
        #expect(B.project(path: "/p/x", name: "x", summary: nil, ideas: []).excerpt == "Project: x")
        let usage = SubscriptionUsage(
            fiveHourPercent: 42.4, fiveHourResetsAt: nil, sevenDayPercent: .nan, sevenDayResetsAt: nil, observedAt: Fixtures.now)
        let dashboard = B.dashboard(usage: usage, health: [("Memory", "warning")])
        #expect(dashboard.excerpt == "Claude 5-hour limit used: 42 %\nClaude 7-day limit used: unknown\nMemory: warning")
        #expect(B.dashboard(usage: nil, health: []).excerpt.contains("5-hour limit used: unknown"))
    }

    @Test func everythingStaysWithinTheBound() {
        let huge = String(repeating: "word ", count: 20_000)
        let record = DecisionRecord(
            id: Fixtures.id(79), sessionId: "s", requestId: "r", toolName: huge, headline: huge, detail: huge,
            status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.now, decidedAt: nil, ruleReason: huge)
        #expect(B.decision(record, session: nil).byteCount <= SupervisorContext.maxBytes)
        let project = B.project(path: "/p", name: huge, summary: huge, ideas: Array(repeating: huge, count: 50))
        #expect(project.byteCount <= SupervisorContext.maxBytes)
    }
}

@MainActor
struct SupervisorPanelModelTests {
    let sent = SentMessages()

    func model(_ make: () -> AppModel = { Models.typical() }) -> AppModel {
        let model = make()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    @Test func theTargetFollowsTheScreen() {
        let model = model()
        #expect(model.supervisorTarget == .decision(Fixtures.decisions[0].id))
        model.show(.sessions)
        #expect(model.supervisorTarget == .sessions)
        model.select(session: "s-9b10")
        #expect(model.supervisorTarget == .session("s-9b10"))
        model.show(.decided)
        #expect(model.supervisorTarget == .decided)
        model.show(.dashboard)
        #expect(model.supervisorTarget == .dashboard)
        model.openProject(ProjectFixtures.path)
        #expect(model.supervisorTarget == .project(ProjectFixtures.path))
        #expect(self.model { Models.empty() }.supervisorTarget == .inbox)
    }

    @Test func labelsContextsAndQuickActions() {
        let model = model()
        let decision = Fixtures.decisions[0].id
        #expect(model.contextLabel(for: .decision(decision)) == "Inbox · Push to main")
        #expect(model.contextLabel(for: .decision(Fixtures.decided[0].id)) == "Inbox · Read docs/pairing.md")
        #expect(model.contextLabel(for: .decision(UUID())) == "Inbox")
        #expect(model.contextLabel(for: .inbox) == "Inbox · 3 waiting")
        #expect(model.contextLabel(for: .sessions) == "Sessions · 5 sessions")
        #expect(model.contextLabel(for: .session("s-9b10")) == "Sessions · docs-site-9b10")
        #expect(model.contextLabel(for: .session("gone")) == "Sessions")
        #expect(model.contextLabel(for: .decided) == "Decided for you · last 3")
        #expect(model.contextLabel(for: .dashboard) == "Dashboard")
        #expect(model.contextLabel(for: .project(ProjectFixtures.path)) == "Project · mission-control")

        #expect(model.supervisorContext(for: .decision(decision)).decisionId == decision)
        #expect(model.supervisorContext(for: .decision(UUID())).item == "3 waiting")
        #expect(model.supervisorContext(for: .inbox).area == .inbox)
        #expect(model.supervisorContext(for: .sessions).item == "5 sessions")
        #expect(model.supervisorContext(for: .session("gone")).item == "5 sessions")
        #expect(model.supervisorContext(for: .session("s-9b10")).excerpt.contains("Recent conversation"))
        #expect(model.supervisorContext(for: .decided).area == .decided)
        #expect(model.supervisorContext(for: .dashboard).excerpt.contains("Waiting for you: 3"))
        #expect(model.supervisorContext(for: .project("/elsewhere")).excerpt == "Project: elsewhere")
        let page = self.model { Models.projectPage() }
        let projectContext = page.supervisorContext(for: .project(ProjectFixtures.path))
        #expect(projectContext.excerpt.contains("Summary:") && projectContext.excerpt.contains("Ideas on the page:"))

        #expect(model.quickActions(for: .decision(decision)) == [.secondOpinion])
        #expect(model.quickActions(for: .decision(Fixtures.decided[0].id)) == [])
        #expect(model.quickActions(for: .session("s-9b10")) == [.sessionDoing, .sessionProgress])
        #expect(model.quickActions(for: .decided) == [.decidedToday])
        #expect(model.quickActions(for: .project("/p")) == [.projectIdeas])
        #expect(model.quickActions(for: .dashboard) == [.dashboardWorry])
        #expect(model.quickActions(for: .inbox) == [])
        #expect(model.quickActions(for: .sessions) == [])
        let disconnected = self.model { Models.typical(connection: .connecting) }
        #expect(disconnected.dashboardHealth.last?.value == "not connected")
    }

    @Test func togglingSubscribesAndRemembers() {
        let scratch = ScratchDefaults()
        let memory = SupervisorPanelMemory(defaults: scratch.defaults)
        let model = model()
        model.useSupervisorPanelMemory(memory)
        #expect(!model.supervisorPanel.isOpen)
        #expect(model.perform(.toggleSupervisor))
        #expect(model.supervisorPanel.isOpen && model.supervisorPanel.isFocused && memory.isOpen)
        #expect(!model.rootTakesKeyboard)
        model.openSupervisorPanel()
        let blur = model.blurToken
        model.toggleSupervisor()
        #expect(!model.supervisorPanel.isOpen && !model.supervisorPanel.isFocused && !memory.isOpen)
        #expect(model.blurToken == blur + 1 && model.rootTakesKeyboard)
        model.closeSupervisorPanel()
        #expect(sent.all == [.openSupervisor, .closeSupervisor])

        // A remembered open panel opens at launch and subscribes once connected.
        memory.save(isOpen: true)
        let later = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let laterSent = SentMessages()
        later.onSend = { laterSent.record($0) }
        later.useSessionDefaults(SessionDefaults(defaults: scratch.defaults))
        #expect(later.supervisorPanel.isOpen && laterSent.all.isEmpty)
        later.apply(.connected)
        #expect(laterSent.all == [.openSupervisor])
        later.apply(.reconnecting(attempt: 1))
        later.toggleSupervisorPanel()
        #expect(laterSent.all == [.openSupervisor])
        later.apply(.connected)
        #expect(laterSent.all == [.openSupervisor])

        // ⌘J does nothing while the New session panel has the keyboard.
        model.beginNewSession()
        #expect(!model.perform(.toggleSupervisor))
        #expect(KeyMap.intent(for: KeyInput(key: "j", modifiers: .command)) == .toggleSupervisor)
    }

    @Test func messagesCarryWhatIsOnScreenUnlessRemoved() {
        let model = model()
        model.openSupervisorPanel()
        model.supervisorPanel.draft = "  Is this safe?  "
        model.sendSupervisorMessage()
        let decision = model.supervisorContext(for: .decision(Fixtures.decisions[0].id))
        #expect(sent.all.last == .sendSupervisorMessage(text: "Is this safe?", context: decision))
        #expect(model.supervisorPanel.draft.isEmpty && model.supervisorPanel.isAwaitingReply)
        #expect(!model.canSendSupervisorMessage)
        model.sendSupervisorQuickAction(.secondOpinion)
        #expect(sent.all.count == 2)
        model.apply(.error("supervisor: the API could not be reached"))
        #expect(!model.supervisorPanel.isAwaitingReply)

        // Pinned: it stays about the decision while the user moves on.
        model.pinPanelContext()
        model.show(.decided)
        #expect(model.panelTarget == .decision(Fixtures.decisions[0].id))
        #expect(model.supervisorQuickActions == [.secondOpinion])
        model.sendSupervisorQuickAction(.secondOpinion)
        #expect(sent.all.last == .sendSupervisorMessage(text: SupervisorQuickAction.secondOpinion.prompt, context: decision))
        model.apply(.error("x"))
        model.followPanelContext()
        #expect(model.panelTarget == .decided)

        // Removed: nothing attached, no quick actions; pinning again takes what is on screen.
        model.removePanelContext()
        #expect(model.panelTarget == nil && model.supervisorQuickActions.isEmpty)
        model.supervisorPanel.draft = "General question"
        model.sendSupervisorMessage()
        #expect(sent.all.last == .sendSupervisorMessage(text: "General question", context: nil))
        model.apply(.error("x"))
        model.pinPanelContext()
        #expect(model.supervisorPanel.contextMode == .pinned(.decided))

        // Nothing to send, too long, or not allowed.
        let count = sent.all.count
        model.supervisorPanel.draft = "   "
        model.sendSupervisorMessage()
        model.supervisorPanel.draft = String(repeating: "a", count: AppModel.supervisorMessageLimit + 1)
        model.sendSupervisorMessage()
        #expect(model.toast?.message.contains("too long") == true)
        model.apply(.supervisorBudget(ProjectFixtures.budget(.stopped)))
        #expect(!model.canSendSupervisorMessage)
        model.supervisorPanel.draft = "hi"
        model.sendSupervisorMessage()
        model.sendSupervisorQuickAction(.decidedToday)
        #expect(sent.all.count == count)
    }

    @Test func theSwitchSendsTheOrdinaryMessageWithTheDoctorArea() {
        let model = model()
        model.show(.dashboard)
        #expect(!model.supervisorPanel.isDoctor)
        model.setSupervisorDoctor(true)
        #expect(model.supervisorPanel.isDoctor)
        // The doctor asks no questions about the screen.
        #expect(model.supervisorQuickActions.isEmpty)
        model.supervisorPanel.draft = "why do my codex hooks fail"
        model.sendSupervisorMessage()
        #expect(sentToSupervisor == [.sendSupervisorMessage(text: "why do my codex hooks fail", context: SupervisorContext(area: .doctor, excerpt: ""))])
        model.apply(.error("x"))

        // On a session, its project goes with the question so the doctor can read its files; nothing else does.
        model.show(.sessions)
        model.select(session: "s-9b10")
        let project = model.panelContextProject
        #expect(project != nil)
        // A quick action is about the screen: the doctor sends none.
        model.sendSupervisorQuickAction(.sessionDoing)
        #expect(sentToSupervisor.count == 1)
        model.supervisorPanel.draft = "and here?"
        model.sendSupervisorMessage()
        #expect(sent.all.last == .sendSupervisorMessage(
            text: "and here?", context: SupervisorContext(area: .doctor, projectPath: project?.path, excerpt: "")))
        model.apply(.error("x"))

        // Off again: messages carry what is on screen, as before.
        model.setSupervisorDoctor(false)
        #expect(!model.supervisorPanel.isDoctor && model.supervisorQuickActions == [.sessionDoing, .sessionProgress])
        model.supervisorPanel.draft = "what now?"
        model.sendSupervisorMessage()
        #expect(sent.all.last == .sendSupervisorMessage(
            text: "what now?", context: model.supervisorContext(for: .session("s-9b10"))))
    }

    @Test func shiftCommandJTurnsTheDoctorOnAndOff() {
        let model = model()
        #expect(KeyMap.intent(for: KeyInput(key: "j", modifiers: [.command, .shift])) == .toggleSupervisorDoctor)
        #expect(KeyMap.intent(for: KeyInput(key: "J", modifiers: [.command, .shift])) == .toggleSupervisorDoctor)
        model.show(.dashboard)
        #expect(!model.supervisorPanel.isOpen)
        #expect(model.perform(.toggleSupervisorDoctor))
        #expect(model.supervisorPanel.isDoctor && model.supervisorPanel.isOpen && model.supervisorPanel.isFocused)
        #expect(model.perform(.toggleSupervisorDoctor))
        #expect(!model.supervisorPanel.isDoctor && model.supervisorPanel.isOpen)
        // On Home the docked panel takes the keyboard; no second copy opens.
        model.closeSupervisorPanel()
        model.show(.home)
        #expect(model.isSupervisorDocked)
        model.toggleSupervisorDoctor()
        #expect(model.supervisorPanel.isDoctor && !model.supervisorPanel.isOpen && model.supervisorPanel.isFocused)
    }

    /// What was sent to the supervisor, other requests left out.
    var sentToSupervisor: [ClientMessage] {
        sent.all.filter { if case .sendSupervisorMessage = $0 { true } else { false } }
    }

    @Test func theDoctorSaysWhatItLooksAtAndWhatItCosts() {
        let model = model()
        model.show(.dashboard)
        #expect(SupervisorDoctorNote.text(project: nil) == "Doctor: Claude Code and Codex setup on the Studio. At most $1.50 a question.")
        #expect(SupervisorDoctorNote.text(project: "atelier")
            == "Doctor: Claude Code and Codex setup on the Studio, and atelier. At most $1.50 a question.")
        #expect(SupervisorDoctorNote.text(project: "at\u{202E}elier\u{1B}[2J")
            == "Doctor: Claude Code and Codex setup on the Studio, and atelier. At most $1.50 a question.")
        model.apply(.supervisorThread([]))
        model.setSupervisorDoctor(true)
        #expect(SupervisorPanelThread.placeholder(model.supervisorPanel).contains("hooks, MCP servers"))
        model.setSupervisorDoctor(false)
        #expect(SupervisorPanelThread.placeholder(model.supervisorPanel).contains("approval"))
    }

    @Test func theHostsThreadIsAppliedSanitized() {
        let model = model()
        let panel = model.supervisorPanel
        let global = ThreadMessage(
            id: Fixtures.id(300), projectPath: ThreadMessage.globalThread, role: .user, body: "hi\u{1B}[2J", at: Fixtures.now,
            ideaId: nil, contextLabel: "Inbox · \u{202E}x")
        let reply = ThreadMessage(
            id: Fixtures.id(301), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "**ok**",
            at: Fixtures.now, ideaId: nil, contextLabel: " ")
        let project = ProjectFixtures.message(1, .user, "project only")
        #expect(!panel.hasLoaded)
        panel.isAwaitingReply = true
        model.apply(.supervisorThread([global, project]))
        #expect(panel.hasLoaded && panel.thread.map(\.id) == [global.id])
        #expect(panel.thread[0].body == "hi" && panel.thread[0].contextLabel == "Inbox · x")
        #expect(panel.isAwaitingReply)
        model.apply(.threadMessage(project))
        model.apply(.threadMessage(reply))
        #expect(panel.thread.map(\.id) == [global.id, reply.id] && !panel.isAwaitingReply)
        #expect(panel.thread[1].contextLabel == nil)
        panel.isAwaitingReply = true
        model.apply(.threadMessage(global))
        #expect(panel.isAwaitingReply && panel.thread.count == 2)
        model.apply(.supervisorThread([global, reply]))
        #expect(!panel.isAwaitingReply)
        let many = (0..<210).map { index in
            ThreadMessage(
                id: UUID(), projectPath: ThreadMessage.globalThread, role: .user, body: "\(index)", at: Fixtures.now, ideaId: nil)
        }
        model.apply(.supervisorThread(many))
        #expect(panel.thread.count == SupervisorPanelStore.threadLimit && panel.thread.last?.body == "209")
    }
}

extension AppModel {
    /// ⌘J as the menu sends it.
    func toggleSupervisor() {
        _ = perform(.toggleSupervisor)
    }
}
