import AppKit
import MCClient
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// What joining the session view with the lifecycle, Git, review, ports and artifacts work
/// added to the UI: the header's "…" tools, the project page's entries, writing while the
/// link is coming back, cached conversations, and the sidebar's theme switch.
@MainActor
@Suite struct FinalMergeUITests {
    static let session = "s-9b10"

    func liveModel(sent: SentMessages = SentMessages()) -> AppModel {
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        model.openLiveView(sessionId: Self.session)
        return model
    }

    // MARK: Starting sessions

    @Test func aNewSessionCarriesItsAgentModelEffortAndCheckout() {
        let sent = SentMessages()
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        model.startSession(
            projectPath: "/p", prompt: " fix it ", permissionMode: .acceptEdits, agent: .codex, model: "gpt-5.5",
            effort: "high", isolation: .worktree)
        model.startSession(projectPath: "/p", prompt: nil)
        #expect(sent.all == [
            .startSession(
                projectPath: "/p", prompt: "fix it", permissionMode: .acceptEdits, agent: .codex, model: "gpt-5.5",
                effort: "high", isolation: .worktree),
            // Claude in the project itself is what every host does without being told.
            .startSession(projectPath: "/p", prompt: nil, permissionMode: .rules),
        ])
    }

    // MARK: Writing while the link is coming back

    @Test func theComposerQueuesWhileReconnectingAndSendsOnReconnect() {
        let sent = SentMessages()
        let model = liveModel(sent: sent)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.canWriteToSession)
        #expect(model.focusComposer())
        model.composerDraft = "run the tests"
        let before = sent.all.count
        model.sendComposer()
        // Nothing goes out, the draft is taken, and the message waits as a chip.
        #expect(sent.all.count == before)
        #expect(model.composerDraft.isEmpty)
        #expect(model.queuedActions.count == 1)

        model.apply(.connected)
        model.apply(.event(seq: 9, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(sent.all.map(\.withoutClientId).contains(.sendText(sessionId: Self.session, text: "run the tests")))
        #expect(model.queuedActions.isEmpty)

        // Unreachable for good: nothing is taken or queued.
        model.apply(.failed("no route"))
        #expect(!model.canWriteToSession)
        model.composerDraft = "later"
        model.sendComposer()
        #expect(model.composerDraft == "later" && model.queuedActions.isEmpty)
        #expect(!model.focusComposer())
    }

    // MARK: Cached conversations

    @Test func aCachedConversationShowsWhileTheHostIsAwayAndContinuesAfterIt() {
        let sent = SentMessages()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        let items = [
            TimelineItem(id: "u1", at: Fixtures.now, kind: .userMessage(text: "fix the flaky test")),
            TimelineItem(id: "a1", at: Fixtures.now, kind: .assistantText(text: "On it.")),
        ]
        model.restore(CachedState(
            savedAt: Fixtures.ago(600), host: "studio", sessions: Fixtures.sessions, pending: [], resolved: [],
            timelines: [CachedTimeline(sessionId: Self.session, items: items, viewedAt: Fixtures.now)]))
        model.openLiveView(sessionId: Self.session)
        // Offline: nothing is watched, and the cached rows are what the session view draws.
        #expect(sent.all.isEmpty)
        let store = try? #require(model.selectedTimeline)
        #expect(store?.state == .ready)
        #expect(store?.lastId == "a1")
        #expect(store?.rows.count == 2)

        // Back online, the watch asks only for what came after the newest cached item.
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(sent.all.contains(.watchTimeline(sessionId: Self.session, after: "a1")))
    }

    // MARK: The header's "…" tools

    @Test func theMoreButtonOpensReviewPortsAndArtifacts() throws {
        let sent = SentMessages()
        let model = liveModel(sent: sent)
        let row = try #require(model.selectedSession)
        let button = SessionMoreButton(model: model, session: row, isLocal: true)

        button.appeared()
        #expect(sent.all.suffix(2) == [.watchPorts(sessionId: row.id), .listChanges(sessionId: row.id, base: .head)])
        button.toggle()
        button.showPorts()
        button.openArtifacts()
        button.closeArtifacts()
        #expect(button.artifacts().sessionId == row.id)
        #expect(button.artifacts().isLocal)
        button.openReview()
        #expect(model.review?.sessionId == row.id)
        button.disappeared()
        #expect(sent.all.last == .unwatchPorts(sessionId: row.id))

        #expect(!SessionMoreButton.hasNews(changes: nil, ports: 0))
        #expect(!SessionMoreButton.hasNews(changes: 0, ports: 0))
        #expect(SessionMoreButton.hasNews(changes: 2, ports: 0))
        #expect(SessionMoreButton.hasNews(changes: nil, ports: 1))
    }

    @Test func theMoreMenuAndItsPortsPanel() throws {
        let model = liveModel()
        let row = try #require(model.selectedSession)
        model.apply(.changes(ReviewFixtures.list()))
        var chosen: [String] = []
        let menu = SessionMoreMenu(
            reviewTitle: model.reviewButtonTitle(sessionId: row.id), portsTitle: PortsButton.title(count: 2),
            onReview: { chosen.append("review") }, onPorts: { chosen.append("ports") },
            onArtifacts: { chosen.append("artifacts") })
        menu.onReview()
        menu.onPorts()
        menu.onArtifacts()
        #expect(chosen == ["review", "ports", "artifacts"])
        assertAppearances(
            of: Canvas { menu.flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius), fill: Palette.surface) },
            size: CGSize(width: 380, height: 220), named: "session-more-menu")

        for panel in [SessionMorePanel.menu, .ports] {
            let button = SessionMoreButton(model: model, session: row, isLocal: false, panel: panel)
            let controller = NSHostingController(rootView: button.popover().frame(width: 480, height: 240))
            #expect(renderPNG(controller, size: CGSize(width: 480, height: 240)) != nil)
        }
    }

    @Test func theHeaderKeepsItsToolsBehindOneButton() throws {
        let model = liveModel()
        let row = try #require(model.selectedSession)
        model.apply(.gitInfo(GitFixtures.info(.session(id: row.id))))
        model.apply(.changes(ReviewFixtures.list()))
        for pane in SessionPane.allCases {
            let header = SessionHeader(model: model, session: row, isEnded: false, pane: pane, isLocal: false)
            assertAppearances(
                of: Canvas(alignment: .top) { header.frame(width: SessionView.columnWidth) },
                size: CGSize(width: 960, height: 110), named: "session-header-\(pane.rawValue)")
        }
    }

    @Test func theComposerSaysWhenTheHostIsUnreachableForGood() throws {
        let model = liveModel()
        model.apply(.failed("no route"))
        let row = try #require(model.selectedSession)
        let view = SessionView(model: model, session: row, host: nil)
        #expect(renderPNG(NSHostingController(rootView: view), size: SnapshotSize.window) != nil)
    }

    @Test func theRunningHostsSupervisorReadsThroughTheEngine() async throws {
        let root = try HostRoot(ntfyEnabled: false)
        defer { root.cleanUp() }
        let runtime = makeRuntime(root)
        #expect(await runtime.supervisorExcerpts(projectPath: "/nowhere").isEmpty)
        try await runtime.start()
        // No session there: the supervisor's own wiring reaches the engine and finds nothing.
        #expect(await runtime.supervisorExcerpts(projectPath: "/nowhere").isEmpty)
        runtime.stop()
    }

    // MARK: Project page

    @Test func theProjectPageListsPortsOnlyOnceItHasSessions() {
        let model = Models.typical()
        func height(_ ids: [String]) -> CGFloat {
            NSHostingController(rootView: ProjectPortsButton(ports: model.ports, sessionIds: ids)).view.fittingSize.height
        }
        #expect(height([]) == 0)
        #expect(height([Self.session]) > 0)
    }

    // MARK: Theme switch

    func settings(_ scratch: ScratchDefaults, applied: @escaping @MainActor (AppearanceChoice) -> Void = { _ in }) -> AppSettings {
        AppSettings(
            preferences: AppPreferences(defaults: scratch.defaults), updater: nil, applyAppearance: applied,
            fontFamilies: { ["Menlo"] })
    }

    @Test func theSidebarsThemeSwitchIsTheSettingsChoice() {
        let scratch = ScratchDefaults()
        var applied: [AppearanceChoice] = []
        let settings = settings(scratch) { applied.append($0) }
        let control = SidebarThemeSwitch(settings: settings, isExpanded: true)
        #expect(settings.appearance == .system)

        control.select(.dark)
        #expect(settings.appearance == .dark)
        // Saved and applied at once, as from Settings → General.
        #expect(AppPreferences(defaults: scratch.defaults).appearance == .dark)
        #expect(applied.last == .dark)

        // The rail's one button moves on: Dark → Light → System → Dark.
        control.cycle()
        #expect(settings.appearance == .light)
        control.cycle()
        #expect(settings.appearance == .system)
        #expect(AppearanceChoice.allCases.map(SidebarThemeSwitch.next(after:)) == [.dark, .light, .system])
        #expect(SidebarThemeSwitch.help(.light) == "Theme: Light")

        var picked: AppearanceChoice?
        ThemeSegment(choice: .light, isSelected: false, onSelect: { picked = $0 }).select()
        #expect(picked == .light)
    }

    @Test func theThemeSwitchInTheSidebarAndTheRail() {
        let scratch = ScratchDefaults()
        let settings = settings(scratch)
        settings.appearance = .dark
        let model = Models.typical()
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true), settings: settings)
                .padding(Metrics.windowInset)
                .background(Palette.canvas),
            size: CGSize(width: 260, height: 760), named: "sidebar-theme")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(), settings: settings)
                .padding(Metrics.windowInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.canvas),
            size: CGSize(width: 96, height: 760), named: "sidebar-theme-rail")
        // Hovered, and each choice marked in turn.
        for choice in AppearanceChoice.allCases {
            settings.appearance = choice
            assertAppearances(
                of: Canvas {
                    VStack(spacing: Metrics.md) {
                        SidebarThemeSwitch(settings: settings, isExpanded: true)
                            .frame(width: Metrics.sidebarWidth - 2 * Metrics.md)
                        SidebarThemeSwitch(settings: settings, isExpanded: false)
                            .frame(width: Metrics.sidebarWidth - 2 * Metrics.md)
                    }
                    .environment(\.sidebarHoverPreview, choice == .light ? [.theme] : [])
                },
                size: CGSize(width: 280, height: 130), named: "theme-switch-\(choice.rawValue)")
        }
        let root = RootView(model: model, terminalHost: nil, sidebar: SidebarLayout(isPinned: true), settings: settings)
        #expect(renderPNG(NSHostingController(rootView: root), size: SnapshotSize.window) != nil)
    }

    // MARK: Orphaned forwards

    @Test func leftoverForwardsAreEndedAndCounted() {
        #expect(AppEnvironment.forwardsNotice(ended: 2) == "ports: ended 2 forwarded port(s) left over from an earlier run")
        #expect(AppEnvironment.forwardsNotice(ended: 0) == "ports: no forwarded ports were left over from an earlier run")
        // The live environment's sweep runs for real: the test runner has no orphans of its own.
        AppEnvironment.live(notifications: { FakeNotificationCenter() }).sweepOrphanedForwards()
    }
}
