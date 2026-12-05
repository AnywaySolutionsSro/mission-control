import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// SES1: the inspector's parts, the header's buttons and the notices, drawn and clicked.
@MainActor
struct SessionInspectorViewTests {
    typealias F = AgentsFixtures
    let sent = SentMessages()

    /// A working Claude session with two subagents, a background shell (idle variant on
    /// request), a plan, two listed files, a port, an MCP server needing a sign-in, the
    /// context, a cost and its usage reported.
    func makeModel(status: SessionStatus = .working) throws -> AppModel {
        let plan = TimelineItem(id: "p", at: Fixtures.now, kind: .plan([
            PlanStep(title: "Build", state: .done), PlanStep(title: "Crawl", state: .active),
        ]))
        let session = F.session(status: status, tasks: [F.shell])
            .with(model: "claude-opus-5-5", contextUsedPercent: 91, costUSD: 4.2)
        let model = F.model(sessions: [session], items: F.conversation + [plan], sent: sent)
        model.artifacts.apply(.artifacts(sessionId: F.claudeId, items: [MentionFixtures.report, MentionFixtures.bundle]))
        model.ports.apply(.ports(sessionId: F.claudeId, ports: [SessionPort(sessionId: F.claudeId, port: 5173, processName: "node", address: .loopbackV6)]))
        model.catalogs = model.catalogs.applying(SessionCatalog(
            sessionId: F.claudeId, commands: [], agents: [], models: [], modes: [],
            mcp: [McpServerInfo(name: "drive", state: .needsAuth, toolCount: nil)]))
        model.dashboardData.sessionUsage[F.claudeId] = SessionUsage(contextPercent: 91, costUSD: 4.2)
        return model
    }

    func render(_ view: some View, width: CGFloat = 1_300, height: CGFloat = 900) {
        #expect(renderPNG(NSHostingController(rootView: view), size: CGSize(width: width, height: height)) != nil)
    }

    func row(_ model: AppModel) throws -> SessionRowModel {
        try #require(model.shownSession)
    }

    // MARK: The inspector

    @Test func everyPartDrawsWithItsContent() throws {
        let model = try makeModel()
        let row = try row(model)
        render(SessionInspector(model: model, session: row, isLocal: false), width: 320)
        render(SessionInspector(model: model, session: row, isLocal: true, isOverlay: true), width: 320)
        // Idle with its shell in the background: the Agents part lists it with Stop.
        let idle = try makeModel(status: .idle)
        render(SessionInspector(model: idle, session: try self.row(idle), isLocal: false), width: 320)
        #expect(InspectorAgentsSection.count(rows: 3, running: 2) == "2 running")
        #expect(InspectorAgentsSection.count(rows: 3, running: 0) == "3")
        #expect(InspectorAgentsSection.count(rows: 0, running: 0) == nil)
    }

    @Test func emptyPartsSaySo() throws {
        let model = F.model(sessions: [F.session(status: .idle)], items: [], sent: sent)
        model.ports.watch([F.claudeId])
        model.ports.apply(.error(PortsModel.oldHostMessage))
        render(SessionInspector(model: model, session: try row(model), isLocal: false), width: 320)
        let fresh = F.model(sessions: [F.session(status: .idle)], items: [], sent: sent)
        render(SessionInspector(model: fresh, session: try row(fresh), isLocal: false), width: 320)
        #expect(InspectorChangesSection.text(count: nil) == "Not counted yet.")
        #expect(InspectorChangesSection.text(count: 0) == "No changed files.")
        #expect(InspectorChangesSection.text(count: 1) == "1 file changed.")
        #expect(InspectorChangesSection.text(count: 4) == "4 files changed.")
        // In a terminal, the panels' links are left out.
        fresh.handToTerminal()
        render(SessionInspector(model: fresh, session: try row(fresh), isLocal: false), width: 320)
    }

    @Test func foldedPartsDrawOnlyTheirHeaders() throws {
        let model = try makeModel()
        for section in InspectorSection.allCases {
            model.sessionInspector.toggle(section)
        }
        render(SessionInspector(model: model, session: try row(model), isLocal: false), width: 320)
        let header = InspectorSectionView(section: .agents, store: model.sessionInspector) { EmptyView() }
        header.toggle()
        #expect(!model.sessionInspector.isCollapsed(.agents))
    }

    @Test func thePartsButtonsAct() throws {
        let model = try makeModel()
        let row = try row(model)
        let store = model.sessionInspector
        let agents = InspectorAgentsSection(model: model, session: row, store: store)
        agents.open(model.agentRows(for: F.claudeId)[0])
        #expect(model.agentsView.open?.sessionId == F.claudeId)
        // Already open: it stays open.
        agents.openAgents()
        #expect(model.agentsView.open != nil)
        agents.toggleTasks()
        agents.stopTask(F.shell.id)
        #expect(sent.commands.contains(.stopTask(id: F.shell.id)))
        InspectorChangesSection(model: model, session: row, store: store).review()
        #expect(model.review?.sessionId == F.claudeId)
        let artifacts = InspectorArtifactsSection(model: model, session: row, isLocal: false, store: store)
        artifacts.list()
        artifacts.showAll()
        render(artifacts.sheet(), width: 900)
        artifacts.closeAll()
        let unlisted = F.model(sessions: [F.session()], items: [], sent: sent)
        InspectorArtifactsSection(model: unlisted, session: try self.row(unlisted), isLocal: false, store: store).list()
        #expect(sent.all.contains { if case .listArtifacts = $0 { true } else { false } })
        let ports = InspectorPortsSection(ports: model.ports, sessionId: F.claudeId, store: store)
        ports.watch()
        ports.unwatch()
        let usage = InspectorUsageSection(model: model, session: row, store: store)
        usage.openContext()
        #expect(model.panels.open?.panel == .context)
        usage.openUsage()
        #expect(model.panels.open?.panel == .usage)
        let mcp = InspectorMcpSection(model: model, session: row, store: store)
        mcp.openPanel()
        #expect(model.panels.open?.panel == .mcp)
        // Sign in with the panel closed opens it again and asks the agent for the page.
        model.closePanel()
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        mcp.signIn("drive")
        #expect(model.panels.open?.panel == .mcp)
        #expect(sent.commands.contains(.mcpLogin(server: "drive")))
        InspectorLink(title: "Go", symbol: "star") {}.action()
    }

    @Test func theInspectorsCloseButtonHidesItWhereItIs() throws {
        let model = try makeModel()
        let row = try row(model)
        model.sessionResized(to: SessionWidthClass(width: 1_200, windowWidth: 1_700))
        SessionInspector(model: model, session: row, isLocal: false).close()
        #expect(model.sessionInspector.placement == .hidden)
        model.sessionResized(to: SessionWidthClass(width: 700, windowWidth: 1_100))
        #expect(model.toggleInspector())
        SessionInspector(model: model, session: row, isLocal: false, isOverlay: true).close()
        #expect(model.sessionInspector.placement == .hidden)
    }

    @Test func usageText() {
        #expect(InspectorUsageSection.percent(0.144) == "14%")
        #expect(InspectorUsageSection.percent(3) == "100%")
        #expect(InspectorUsageSection.level(0.95) == .critical)
        #expect(InspectorUsageSection.costText(4.2) == "≈ $4.20 so far (≈ list price, not a bill)")
        #expect(InspectorMcpSection.count(3, needSignIn: 0) == "3")
        #expect(InspectorMcpSection.count(3, needSignIn: 2) == "3 · 2 need sign-in")
        let meter = MeterModel(id: "c", title: "Claude weekly", value: "2%", fraction: 0.02, level: .normal, caption: "")
        let other = MeterModel(id: "x", title: "Codex weekly", value: "0%", fraction: 0, level: .normal, caption: "")
        #expect(InspectorUsageSection.meters([meter, other], agent: .claude) == [meter])
    }

    // MARK: The header

    @Test func theHeaderDrawsAtEveryFitAndItsButtonsAct() throws {
        let model = try makeModel()
        let row = try row(model)
        for fit in SessionHeaderFit.allCases {
            render(SessionHeader(model: model, session: row, isEnded: false, isLocal: false, fit: fit), height: 60)
        }
        render(SessionHeader(model: model, session: row, isEnded: true, isLocal: false), height: 60)
        model.requestEndSelected()
        render(SessionHeader(model: model, session: row, isEnded: false, isLocal: false), height: 60)
        let header = SessionHeader(model: model, session: row, isEnded: false, isLocal: false)
        model.sessionResized(to: SessionWidthClass(width: 1_200, windowWidth: 1_700))
        header.toggleInspector()
        #expect(model.sessionInspector.placement == .hidden)
        header.restart()
        var toggles = 0
        InspectorToggle(isShown: true) { toggles += 1 }.toggle()
        #expect(toggles == 1)
        #expect(InspectorToggle.title(isShown: true) == "Hide the inspector")
        #expect(InspectorToggle.title(isShown: false) == "Show the inspector")
        model.closeAgents()
        RunningAgentsChip(model: model, sessionId: F.claudeId).open()
        #expect(model.agentsView.open?.sessionId == F.claudeId)
        #expect(RunningAgentsChip.help(2) == "2 agents running · ⇧⌘A")
        render(RunningAgentsChip(model: model, sessionId: F.claudeId), width: 200, height: 40)
    }

    @Test func theMoreMenuListsWhatTheLineLeftOut() {
        let menu = SessionMoreMenu(
            reviewTitle: "Review changes", portsTitle: "Ports", onReview: {}, onPorts: {}, onArtifacts: {},
            folded: ["Claude · bypass", "atelier · main"])
        render(menu, width: 320, height: 400)
    }

    // MARK: Notices and the session view

    @Test func aNoticeExpandsAndPutsItselfAway() throws {
        var dismissed: [SessionBanner] = []
        let banners = SessionBanners(
            banners: [.crashed, .interrupted], agent: .claude, now: Fixtures.now,
            actions: SessionBannerActions(openInTerminal: {}, signIn: {}, openMcp: {}, resume: {}), trailingGap: 0,
            onDismiss: { dismissed.append($0) })
        render(banners, width: 700, height: 120)
        let row = SessionBannerRow(
            banner: .crashed, agentName: "Claude", now: Fixtures.now, button: nil,
            onDismiss: { dismissed.append($0) }, isExpanded: true)
        render(row, width: 400, height: 120)
        row.toggle()
        // The row's × hands its own notice to the list's dismiss.
        row.dismiss()
        #expect(dismissed == [.crashed])
    }

    @Test func theSessionViewPlacesTheInspectorAndForwardsItsWidth() throws {
        let model = try makeModel()
        let row = try row(model)
        let view = SessionView(model: model, session: row, host: nil)
        view.resized(to: SessionWidthClass(width: 1_200, windowWidth: 1_700))
        #expect(model.sessionInspector.widthClass?.isWide == true)
        view.inspectorChanged()
        render(view, width: 1_300)
        view.resized(to: SessionWidthClass(width: 700, windowWidth: 1_100))
        view.inspectorChanged()
        #expect(model.toggleInspector())
        render(SessionView(model: model, session: row, host: nil), width: 760)
        model.catalogs = model.catalogs.applying(SessionCatalog(
            sessionId: F.claudeId, commands: [], agents: [], models: [], modes: [],
            mcp: [McpServerInfo(name: "drive", state: .needsAuth, toolCount: nil)]))
        let notice = try #require(model.notices(for: F.claudeId).first)
        view.dismissNotice(notice)
        #expect(model.notices(for: F.claudeId).isEmpty)
    }

    // MARK: SES2: what the gate found undrawn

    @Test func theLiveSessionsPortsAndChangesShowTheirCounts() throws {
        let model = try makeModel()
        let row = try row(model)
        let store = model.sessionInspector
        // The host lists ports only for a watched session.
        model.ports.watch([F.claudeId])
        model.ports.apply(.ports(sessionId: F.claudeId, ports: [
            SessionPort(sessionId: F.claudeId, port: 5173, processName: "node", address: .loopbackV6),
        ]))
        #expect(model.ports.ports(for: [F.claudeId]).count == 1)
        model.changeCounts[F.claudeId] = 3
        render(InspectorPortsSection(ports: model.ports, sessionId: F.claudeId, store: store), width: 320, height: 200)
        render(InspectorChangesSection(model: model, session: row, store: store), width: 320, height: 200)
        render(InspectorPlanSection(timeline: nil, store: store), width: 320, height: 100)
    }

    @Test func backgroundWorkDrawsInTheHeaderAndTheAgentsPart() throws {
        let model = try makeModel(status: .idle)
        let row = try row(model)
        #expect(row.showsBackground)
        render(SessionHeader(model: model, session: row, isEnded: false, isLocal: false), height: 60)
        // Its list open (the inspector's default) and folded (its Hide).
        for expanded in [true, false] {
            render(
                BackgroundWorkView(tasks: row.backgroundTasks, agent: .claude, isExpanded: expanded, onToggle: {}, onStop: { _ in }),
                width: 320, height: 160)
        }
        // One running subagent: "1 agent".
        let one = F.model(sessions: [F.session(tasks: [F.shell])], items: [F.task("t9", "Look around")], sent: sent)
        #expect(one.runningAgents(in: F.claudeId) == 2)
        let single = F.model(sessions: [F.session()], items: [F.task("t9", "Look around")], sent: sent)
        #expect(single.runningAgents(in: F.claudeId) == 1)
        render(RunningAgentsChip(model: single, sessionId: F.claudeId), width: 200, height: 40)
    }

    @Test func theOverlaySlidesUnlessMotionIsReduced() {
        _ = InspectorMotion.overlayTransition(reduceMotion: false)
        _ = InspectorMotion.overlayTransition(reduceMotion: true)
        #expect(InspectorMotion.overlay(reduceMotion: true) == nil)
        #expect(InspectorMotion.overlay(reduceMotion: false) != nil)
    }
}

