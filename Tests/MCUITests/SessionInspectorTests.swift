import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// SES1: the compact session header, the notices, the inspector and its key, the docked
/// "Jump to latest" and the message time on the copy button.
@MainActor
@Suite(.snapshots(record: .missing))
struct SessionInspectorTests {
    static let id = "s-7f3a"
    let sent = SentMessages()

    /// The typical model with `id` open, its plan and tools answered, the model and context
    /// reported and its Git facts known.
    func makeModel(_ id: String = Self.id) throws -> AppModel {
        let sent = sent
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        model.show(.sessions)
        model.select(session: id)
        model.apply(.timeline(sessionId: id, items: SessionViewSnapshotTests.planAndTools, reset: true))
        let session = try #require(model.sessions.first { $0.id == id })
        model.apply(.event(seq: 60, .sessionUpdated(session.with(model: "claude-opus-5-5", contextUsedPercent: 14, costUSD: 1.25))))
        model.git.apply(.gitInfo(GitFixtures.info()))
        return model
    }

    /// `servers` as the open session's MCP servers.
    static func list(_ model: AppModel, _ servers: [McpServerInfo]) {
        model.catalogs = model.catalogs.applying(
            SessionCatalog(sessionId: id, commands: [], agents: [], models: [], modes: [], mcp: servers))
    }

    /// The session view's width in a window `width` wide, with the sidebar's rail and the
    /// sessions list shown (and with the list hidden).
    static func sessionWidth(window width: CGFloat, listShown: Bool = true) -> CGFloat {
        width - Metrics.sidebarRailWidth - 2 * Metrics.contentInset - (listShown ? SessionsBoard.listColumnWidth : 0)
    }

    // MARK: Layout at 1700, 1300, 1100 and 900 pt

    @Test(arguments: [
        (1_700, SessionHeaderFit.project, true), (1_300, .chips, false), (1_100, .minimal, false), (960, .tight, false),
        (900, .tight, false),
    ] as [(CGFloat, SessionHeaderFit, Bool)])
    func theWindowWidthsHaveTheirFitAndColumn(window: CGFloat, fit: SessionHeaderFit, isWide: Bool) {
        let widthClass = SessionWidthClass(width: Self.sessionWidth(window: window), windowWidth: window)
        #expect(widthClass.fit == fit, "\(window)")
        #expect(widthClass.isWide == isWide)
        // Hiding the list widens the session but not the window: the column stays as it was.
        let listHidden = SessionWidthClass(width: Self.sessionWidth(window: window, listShown: false), windowWidth: window)
        #expect(listHidden.isWide == isWide)
        // At the column's narrowest window, with the sidebar pinned and the list shown, the
        // conversation keeps 520 pt.
        let pinned = SessionInspectorLayout.columnMinWindowWidth - Metrics.sidebarWidth - 2 * Metrics.contentInset
            - SessionsBoard.listColumnWidth - SessionInspectorLayout.columnTravel
        #expect(pinned >= 520)
    }

    @Test func fitsStepDownByWidthAndShowLessEachStep() {
        #expect(SessionHeaderFit.of(width: 2_000) == .full)
        #expect(SessionHeaderFit.of(width: 1_310) == .full)
        #expect(SessionHeaderFit.of(width: 1_309) == .project)
        #expect(SessionHeaderFit.of(width: 1_080) == .project)
        #expect(SessionHeaderFit.of(width: 740) == .chips)
        #expect(SessionHeaderFit.of(width: 739) == .minimal)
        #expect(SessionHeaderFit.of(width: 650) == .minimal)
        #expect(SessionHeaderFit.of(width: 649) == .tight)
        #expect(SessionHeaderFit.of(width: 0) == .tight)
        #expect(SessionHeaderFit.full.showsModel && !SessionHeaderFit.project.showsModel)
        #expect(SessionHeaderFit.project.showsProject && !SessionHeaderFit.chips.showsProject)
        #expect(SessionHeaderFit.chips.showsChips && !SessionHeaderFit.minimal.showsChips)
        #expect(SessionHeaderFit.minimal.labelsButtons && !SessionHeaderFit.tight.labelsButtons)
        #expect(SessionHeaderFit.tight < .full)
    }

    /// Each fit's line, laid out as small as it goes, is no wider than the narrowest header
    /// that uses it: nothing is ever squeezed or wrapped. The name is long; the plan's step,
    /// the Git chip, the model and the context are all there.
    @Test(arguments: SessionHeaderFit.allCases)
    func eachFitsLineFitsItsNarrowestWidth(fit: SessionHeaderFit) throws {
        let model = try makeModel()
        let session = try #require(model.shownSession)
        let header = SessionHeader(model: model, session: session, isEnded: false, isLocal: false, fit: fit)
        let host = NSHostingController(rootView: header)
        let smallest = host.sizeThatFits(in: CGSize(width: 1, height: 400))
        let narrowest = SessionHeaderFit.thresholds.first { $0.fit == fit }?.minWidth ?? SessionHeaderFit.tightMinWidth
        #expect(smallest.width <= narrowest, "\(fit): \(smallest.width) > \(narrowest)")
        // One line: the header is as tall as a control.
        #expect(smallest.height <= Metrics.controlHeight + 2)
    }

    @Test func theFoldedFactsGoToTheMoreMenu() throws {
        let model = try makeModel()
        let session = try #require(model.shownSession)
        let all = SessionHeader.folded(fit: .tight, session: session, mode: .bypass, branch: "main")
        #expect(all == ["Claude · bypass", "atelier · main", "claude-opus-5-5 · 14% context"])
        #expect(SessionHeader.folded(fit: .full, session: session, mode: .rules, branch: nil).isEmpty)
        #expect(SessionHeader.folded(fit: .project, session: session, mode: .rules, branch: nil) == ["claude-opus-5-5 · 14% context"])
        #expect(SessionHeader.folded(fit: .chips, session: session, mode: .rules, branch: nil).first == "atelier")
        #expect(SessionHeader.modelText(modelName: nil, contextUsed: nil) == nil)
        #expect(SessionHeader.modelText(modelName: nil, contextUsed: 2) == "100% context")
    }

    @Test func theStatusSaysWhatTheAgentDoes() throws {
        let model = try makeModel()
        let session = try #require(model.shownSession)
        let now = try #require(model.timelines[Self.id]?.now)
        #expect(SessionActivityChip.text(now: now, session: session).hasPrefix("waiting on you · "))
        #expect(SessionActivityChip.text(now: NowModel(plan: nil), session: session) == "waiting on you")
    }

    // MARK: The inspector's state and key

    @Test func onAWideSessionTheKeyHidesTheColumnAndKeepsTheChoice() throws {
        let model = try makeModel()
        var saved: [Bool] = []
        model.sessionInspector.useShownPreference(true) { saved.append($0) }
        model.sessionResized(to: SessionWidthClass(width: 1_200, windowWidth: 1_700))
        #expect(model.sessionInspector.placement == .column)
        #expect(model.perform(.toggleInspector))
        #expect(model.sessionInspector.placement == .hidden)
        #expect(model.perform(.toggleInspector))
        #expect(model.sessionInspector.placement == .column)
        #expect(saved == [false, true])
    }

    @Test func onANarrowSessionItShowsOverTheConversationForTheVisit() throws {
        let model = try makeModel()
        var saved: [Bool] = []
        model.sessionInspector.useShownPreference(true) { saved.append($0) }
        model.sessionResized(to: SessionWidthClass(width: 700, windowWidth: 1_100))
        #expect(model.sessionInspector.placement == .hidden)
        #expect(model.toggleInspector())
        #expect(model.sessionInspector.placement == .overlay)
        // Widening past the column's width drops the overlay: the column shows instead.
        model.sessionResized(to: SessionWidthClass(width: 1_100, windowWidth: 1_500))
        #expect(model.sessionInspector.placement == .column)
        model.sessionResized(to: SessionWidthClass(width: 700, windowWidth: 1_100))
        #expect(model.sessionInspector.placement == .hidden)
        #expect(model.toggleInspector())
        model.closeInspectorOverlay()
        #expect(model.sessionInspector.placement == .hidden)
        model.closeInspectorOverlay()
        #expect(saved.isEmpty)
        // The same class again changes nothing.
        model.sessionResized(to: SessionWidthClass(width: 700, windowWidth: 1_100))
        #expect(model.sessionInspector.widthClass == SessionWidthClass(fit: .minimal, isWide: false))
    }

    @Test func theKeyWorksFromTheComposerAndKeepsTheKeyboardThere() throws {
        let model = try makeModel()
        model.sessionResized(to: SessionWidthClass(width: 1_200, windowWidth: 1_700))
        model.isComposerFocused = true
        let focus = model.focus.current
        #expect(model.handle(KeyInput(key: "i", modifiers: [.control, .command])))
        #expect(model.sessionInspector.placement == .hidden)
        #expect(model.isComposerFocused)
        #expect(model.focus.current == focus)
    }

    @Test func theKeyDoesNothingOffTheSessionsPage() throws {
        let model = try makeModel()
        model.show(.home)
        #expect(!model.canToggleInspector)
        #expect(!model.toggleInspector())
    }

    @Test func theShortcutIsInTheCatalogOnce() {
        let rows = ShortcutCatalog.all.filter { $0.intent == .toggleInspector }
        #expect(rows.map(\.hint) == ["⌃⌘I"])
        let chord = KeyInput(key: "i", modifiers: [.control, .command])
        #expect(ShortcutCatalog.all.filter { $0.keys == chord }.count == 1)
        #expect(KeyIntent.userActions.contains(.toggleInspector))
    }

    @Test func sectionsFoldAndOpenAgain() {
        let store = SessionInspectorStore()
        #expect(!store.isCollapsed(.agents))
        store.toggle(.agents)
        #expect(store.isCollapsed(.agents))
        store.toggle(.agents)
        #expect(!store.isCollapsed(.agents))
        #expect(Set(InspectorSection.allCases.map(\.title)).count == InspectorSection.allCases.count)
        #expect(InspectorSection.allCases.allSatisfy { !$0.symbol.isEmpty && $0.id == $0.rawValue })
    }

    @Test func thePreferenceIsShownUnlessHidden() throws {
        let defaults = try #require(UserDefaults(suiteName: "ses1-\(UUID().uuidString)"))
        let preferences = AppPreferences(defaults: defaults)
        #expect(preferences.sessionInspectorShown)
        preferences.sessionInspectorShown = false
        #expect(!preferences.sessionInspectorShown)
    }

    // MARK: Notices

    @Test func aDismissedNoticeGoesUntilItChanges() throws {
        let model = try makeModel()
        let one = SessionBanner.mcpNeedsAuth(["drive"])
        #expect(model.notices(for: Self.id).isEmpty)
        // Not shown: nothing to put away.
        model.dismissNotice(one, sessionId: Self.id)
        #expect(model.sessionInspector.dismissed(in: Self.id).isEmpty)
        Self.list(model, [McpServerInfo(name: "drive", state: .needsAuth, toolCount: nil)])
        #expect(model.notices(for: Self.id) == [one])
        model.dismissNotice(one, sessionId: Self.id)
        #expect(model.notices(for: Self.id).isEmpty)
        model.dismissNotice(one, sessionId: Self.id)
        #expect(model.sessionInspector.dismissed(in: Self.id) == [one])
        Self.list(
            model, [McpServerInfo(name: "drive", state: .needsAuth, toolCount: nil), McpServerInfo(name: "mail", state: .needsAuth, toolCount: nil)])
        #expect(model.notices(for: Self.id) == [.mcpNeedsAuth(["drive", "mail"])])
    }

    @Test func aNoticeReadsAsOneLineWithItsWholeTextInTheTooltip() {
        let row = SessionBannerRow(
            banner: .interrupted, agentName: "Claude", now: Fixtures.now, button: nil, onDismiss: { _ in })
        #expect(row.fullText == "This session was interrupted. Its agent stopped when the Studio restarted. Your next message resumes it.")
        let styled = SessionBannerRow.styled(title: "T", message: "M")
        #expect(String(styled.characters) == "T  M")
    }

    // MARK: The two glitches

    @Test func theMessageTimeIsTheCopyButtonsTooltip() {
        #expect(CopyButton.help(sentAt: "5 Dec 2026 at 11:21") == "Copy · sent 5 Dec 2026 at 11:21")
        #expect(CopyButton.help(sentAt: nil) == "Copy")
    }

    @Test func jumpToLatestSitsOnItsOwnBand() {
        let dock = JumpToLatestDock(pill: JumpToLatestPill(unseenCount: 3, keys: "End ⌘↓", onJump: {}))
        assertAppearances(of: dock.frame(width: 600), size: CGSize(width: 600, height: 80), named: "jump-dock")
    }

    // MARK: Snapshots (checked by eye)

    /// 900 pt is under the window's minimum (`RootView.minimumSize`, 960 pt): the narrowest
    /// window is drawn at that minimum instead.
    @Test(arguments: [1_700, 1_300, 1_100, 960] as [CGFloat])
    func theSessionAtEachWidth(window: CGFloat) throws {
        #expect(window >= RootView.minimumSize.width)
        let model = try makeModel()
        model.sessionResized(to: SessionWidthClass(width: Self.sessionWidth(window: window), windowWidth: window))
        Self.list(model, [McpServerInfo(name: "drive", state: .needsAuth, toolCount: nil)])
        assertAppearances(
            of: RootView(model: model, terminalHost: SessionViewSnapshotTests.studio),
            size: CGSize(width: window, height: 820), named: "session-\(Int(window))")
    }

    @Test func theInspectorOverANarrowSession() throws {
        let model = try makeModel()
        model.sessionResized(to: SessionWidthClass(width: Self.sessionWidth(window: 1_100), windowWidth: 1_100))
        #expect(model.toggleInspector())
        assertAppearances(
            of: RootView(model: model, terminalHost: SessionViewSnapshotTests.studio),
            size: CGSize(width: 1_100, height: 820), named: "inspector-overlay", appearances: [.aqua])
    }
}
