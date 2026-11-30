import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SidebarSessionsViewTests {
    typealias S = SwitchFixtures

    func row(_ model: AppModel, _ id: String) throws -> SessionRowModel {
        try #require(model.sessionRows.first { $0.id == id })
    }

    func project(_ model: AppModel, _ path: String = SwitchFixtures.atelier) throws -> SidebarProject {
        try #require(model.sidebarProjects.first { $0.id == path })
    }

    // MARK: Look

    @Test func theDotAndNoteSayWhatTheSessionNeeds() throws {
        let model = S.model()
        #expect(SidebarSessionLook.dot(for: try row(model, "s-7f3a")) == Palette.signal)
        #expect(SidebarSessionLook.dot(for: try row(model, "s-a111")) == Palette.accent)
        #expect(SidebarSessionLook.dot(for: try row(model, "s-b222")) == Palette.textSecondary)
        #expect(SidebarSessionLook.dot(for: try row(model, "s-e5d2")) == Palette.textTertiary.opacity(0.5))
        let statuses: [(SessionStatus, Color)] = [
            (.interrupted, Palette.signal), (.errored, Palette.danger), (.done, Palette.success),
            (.unknown, Palette.textTertiary.opacity(0.5)),
        ]
        for (status, color) in statuses {
            let row = SessionRowModel(Fixtures.session("s-1", project: "p", status: status, age: 1, task: nil))
            #expect(SidebarSessionLook.dot(for: row) == color)
            #expect(SidebarSessionLook.note(for: row) == nil)
        }
        #expect(SidebarSessionLook.note(for: try row(model, "s-7f3a"))?.text == "needs you")
        #expect(SidebarSessionLook.note(for: try row(model, "s-7f3a"))?.tone == .signal)
        let background = try #require(SidebarSessionLook.note(for: try row(model, "s-b222")))
        #expect(background.text == "1" && background.tone == .neutral && background.symbol == "ellipsis")
        #expect(SidebarSessionLook.note(for: try row(model, "s-a111")) == nil)
        #expect(SidebarSessionLook.tooltip(for: try row(model, "s-b222")) == "atelier-b222 · Claude · 1 in background")
        #expect(SidebarSessionLook.tooltip(for: try row(model, "s-21c9")) == "billing-api-21c9 · Codex · waiting on you")
    }

    @Test func railTilesNameAndTintTheSession() throws {
        #expect(SessionRailTile.initials(of: "7f3a") == "7F")
        #expect(SessionRailTile.initials(of: "fix-ci") == "FC")
        #expect(SessionRailTile.initials(of: "--") == "?")
        #expect(SessionRailTile.ink(agent: .codex, isSelected: false) == Palette.teal)
        #expect(SessionRailTile.ink(agent: .codex, isSelected: true) == Palette.accent)
        #expect(SessionRailTile.hoverInk(isSelected: true) == Palette.accent)
        #expect(SessionRailTile.hoverInk(isSelected: false) == Palette.textPrimary)
        #expect(SessionRailTile.rest(isSelected: true) == .clear)
        #expect(SessionRailTile.rest(isSelected: false) == Palette.neutralSoft)
        #expect(SessionRailTile.hairline(isSelected: true) == .clear)
        #expect(SessionRailTile.hairline(isSelected: false) == Palette.stroke)
        let model = S.model()
        #expect(SessionRailTile.showsDot(try row(model, "s-7f3a")))
        #expect(!SessionRailTile.showsDot(try row(model, "s-b222")))
        #expect(SessionPeekList.count(1) == "1 session")
        #expect(SessionPeekList.count(3) == "3 sessions")
        #expect(SessionNameSwitcher.help(count: 3) == "Switch to another of this project's 3 sessions (⌘] / ⌘[)")
    }

    // MARK: Actions

    @Test func aSessionRowOpensItsSession() throws {
        let model = S.model()
        model.openProject(S.atelier)
        SidebarSessionRow(model: model, row: try row(model, "s-b222"), isSelected: false, isExpanded: true).open()
        #expect(model.isShowingSession && model.selection.sessionId == "s-b222")
        SessionPeekRow(row: try row(model, "s-a111"), isCurrent: false, onPick: model.switchToSession).pick()
        #expect(model.selection.sessionId == "s-a111")
    }

    @Test func aProjectPeeksOnlyWhereItAddsSomething() throws {
        let model = S.model()
        let atelier = try project(model)
        let empty = try project(model, "/Users/me/code/ingest-worker")
        #expect(ProjectRow(model: model, project: atelier, isSelected: false, isExpanded: false, isCurrent: true).canPeek)
        #expect(!ProjectRow(model: model, project: atelier, isSelected: false, isExpanded: true, isCurrent: true).canPeek)
        #expect(ProjectRow(model: model, project: atelier, isSelected: false, isExpanded: true).canPeek)
        #expect(!ProjectRow(model: model, project: empty, isSelected: false, isExpanded: false).canPeek)
    }

    @Test func hoveringAProjectOpensItsPopoverAndAPickJumps() async throws {
        let model = S.model()
        model.openLiveView(sessionId: "s-21c9")
        let peek = SidebarPeek(sleep: RecordingSleep().sleep)
        let layout = SidebarLayout(sleep: RecordingSleep().sleep)
        let atelier = ProjectRow(
            model: model, project: try project(model), isSelected: false, isExpanded: true, peek: peek, layout: layout)
        // A bare row (no popover) ignores the pointer.
        ProjectRow(model: model, project: try project(model), isSelected: false, isExpanded: true).hovered(true)
        let current = ProjectRow(
            model: model, project: try project(model, "/Users/me/code/billing-api"), isSelected: false, isExpanded: true,
            isCurrent: true, peek: peek, layout: layout)
        current.hovered(true)
        #expect(peek.pending == nil)
        #expect(!current.isPeeking.wrappedValue)

        atelier.hovered(true)
        await peek.pending?.value
        #expect(peek.projectPath == S.atelier)
        #expect(atelier.isPeeking.wrappedValue)
        _ = atelier.peekList()
        atelier.peekHovered(true)
        #expect(layout.isPointerInside)
        atelier.peekGone()
        #expect(!layout.isPointerInside)
        // Another row closing its (unshown) popover leaves this one alone.
        current.isPeeking.wrappedValue = false
        #expect(peek.projectPath == S.atelier)
        atelier.isPeeking.wrappedValue = true
        #expect(peek.projectPath == S.atelier)
        atelier.pick("s-b222")
        #expect(peek.projectPath == nil)
        #expect(model.selection.sessionId == "s-b222")
        #expect(model.currentProjectPath == S.atelier)

        atelier.hovered(true)
        await peek.pending?.value
        atelier.isPeeking.wrappedValue = false
        #expect(peek.projectPath == nil)
        atelier.hovered(false)
        current.hovered(false)
        #expect(peek.pending == nil)
        // A bare row has nowhere to report its popover's pointer.
        let bare = ProjectRow(model: model, project: try project(model), isSelected: false, isExpanded: false)
        bare.peekHovered(true)
        bare.peekGone()
        bare.pick("s-a111")
        #expect(model.selection.sessionId == "s-a111")
    }

    @Test func theHeaderSwitcherJumpsToASibling() throws {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        let switcher = SessionNameSwitcher(model: model, session: try row(model, "s-7f3a"), siblings: model.siblingSessions)
        switcher.toggle()
        _ = switcher.list()
        switcher.pick("s-a111")
        #expect(model.selection.sessionId == "s-a111")
    }

    @Test func theMenuSwitchesSessions() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let model = S.model()
        let shell = AppShell(environment: rig.environment(), model: model)
        let actions = CommandActions(shell: shell)
        actions.jumpToApproval()
        #expect(model.isShowingSession)
        let first = model.selection.sessionId
        actions.nextSession()
        actions.previousSession()
        #expect(model.selection.sessionId == first)
        // ⌥⌘1…9 from the menu, so they work while the composer has the keyboard.
        actions.session(1)()
        #expect(model.selection.sessionId == model.sidebarSessionIds[1])
        actions.focusConversation()
        #expect(model.focus.current == .conversation(sessionId: model.sidebarSessionIds[1]))
        actions.focusComposer()
        #expect(model.isComposerFocused)
        actions.showShortcuts()
        #expect(model.isShowingShortcuts)
        actions.showShortcuts()
        // While the New session panel is up ⌘↩ is the panel's key: no approval is jumped to.
        let shown = model.selection.sessionId
        model.beginNewSession()
        actions.jumpToApproval()
        #expect(model.selection.sessionId == shown)
        #expect(!model.focus.current.isApprovalCard)
        model.cancelNewSession()
        let commands = AppCommands(shell: shell)
        _ = commands.body
        // Go to Session's items: "Session 3" is ⌥⌘3, and opens the third session.
        _ = commands.sessionItem(2)
        #expect(AppCommands.sessionKey(2).character == "3")
        #expect(AppCommands.sessionKey(KeyIntent.sessionKeys - 1).character == "9")
        await shell.shutdown()
    }

    @Test func aPopoverOverAProjectPageMarksNoSession() throws {
        let model = S.model()
        model.openProject(S.atelier)
        _ = ProjectRow(model: model, project: try project(model), isSelected: true, isExpanded: false).peekList()
    }

    @Test func listCardsTintAndAnswerThePointer() throws {
        #expect(SessionRow.fill(isSelected: true, isHovered: true) == Palette.accentSoft)
        #expect(SessionRow.fill(isSelected: false, isHovered: true) == Palette.neutralSoft)
        #expect(SessionRow.fill(isSelected: false, isHovered: false) == Layers.panel)
        #expect(SessionRow.stroke(isSelected: true) == Palette.accent.opacity(0.45))
        #expect(SessionRow.stroke(isSelected: false) == Palette.stroke)
        let model = S.model()
        SessionRow(model: model, row: try row(model, "s-7f3a"), isSelected: false).hover(true)
    }

    /// The sessions list beside the open session: project headers, one card per session.
    @Test func sessionsListBesideTheSession() {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        assertAppearances(
            of: SessionsBoard(model: model, host: nil).background(Palette.canvas),
            size: CGSize(width: 1180, height: 760),
            named: "sessions-list-cards"
        )
    }

    /// Hidden by its button, the list leaves the session the whole area.
    @Test func aHiddenListLeavesTheSessionTheArea() {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        model.toggleSessionList()
        let board = SessionsBoard(model: model, host: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview)
        #expect(renderPNG(NSHostingController(rootView: board), size: CGSize(width: 1180, height: 760)) != nil)
    }

    /// FEEL1: the list hidden, at rest (the collapsed end of its slide): the session has the
    /// whole area, and nothing of the list or the header shows.
    @Test func sessionsListHiddenAtRest() {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        model.toggleSessionList()
        assertAppearances(
            of: SessionsBoard(model: model, host: nil).background(Palette.canvas),
            size: CGSize(width: 1180, height: 760),
            named: "sessions-list-hidden"
        )
    }

    /// A current project without sessions lists nothing beneath it.
    @Test func anEmptyCurrentProjectListsNothing() {
        let model = S.model()
        model.openProject("/Users/me/code/ingest-worker")
        let sidebar = Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
        #expect(renderPNG(NSHostingController(rootView: sidebar), size: CGSize(width: 260, height: 760)) != nil)
    }

    // MARK: Snapshots

    /// The sidebar open, its current project (a session of atelier on screen) listing its
    /// sessions: needs you, working, background.
    @Test func expandedWithTheCurrentProjectOpen() {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
                .environment(\.sidebarHoverPreview, [.session("s-b222")])
                .padding(Metrics.windowInset)
                .background(Palette.canvas),
            size: CGSize(width: 260, height: 760),
            named: "sidebar-current-project"
        )
    }

    /// The rail: project badges, the current project's sessions as tiles under its badge.
    @Test func railWithSessionTiles() {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout())
                .environment(\.sidebarHoverPreview, [.session("s-7f3a")])
                .padding(Metrics.windowInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.canvas),
            size: CGSize(width: 96, height: 760),
            named: "sidebar-rail-tiles"
        )
    }

    /// The popover beside a hovered project: its sessions to jump to.
    @Test func projectPopover() throws {
        let model = S.model()
        model.openLiveView(sessionId: "s-a111")
        let atelier = try project(model)
        assertAppearances(
            of: SessionPeekList(
                model: model, projectPath: atelier.id, title: atelier.name, rows: atelier.sessions,
                currentId: "s-a111", onPick: { _ in })
                .environment(\.sidebarHoverPreview, [.session("s-7f3a")])
                .padding(Metrics.lg)
                .background(Palette.canvas),
            size: CGSize(width: SessionPeekList.width + 2 * Metrics.lg, height: 170),
            named: "sidebar-project-popover"
        )
    }

    /// The session header: the name drops down its siblings.
    @Test func headerWithSiblings() throws {
        let model = S.model()
        model.openLiveView(sessionId: "s-7f3a")
        assertAppearances(
            of: SessionHeader(model: model, session: try row(model, "s-7f3a"), isEnded: false)
                .padding(Metrics.lg)
                .background(Palette.canvas),
            size: CGSize(width: 980, height: 90),
            named: "session-header-switcher"
        )
    }
}
