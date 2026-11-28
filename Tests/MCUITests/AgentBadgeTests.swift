import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The agent (Claude or Codex) is always shown next to a session.
@MainActor
struct AgentBadgeTests {
    @Test func rowsCarryTheirAgent() {
        let model = Models.typical()
        let agents = Dictionary(uniqueKeysWithValues: model.sessionRows.map { ($0.id, $0.agent) })
        #expect(agents["s-7f3a"] == .claude)
        #expect(agents["s-21c9"] == .codex)
        #expect(agents["s-9b10"] == .codex)
    }

    /// Under its project, a session is shown without the project's name in front.
    @Test func shortNamesDropTheProjectPrefix() {
        let model = Models.typical()
        let short = Dictionary(uniqueKeysWithValues: model.sessionRows.map { ($0.id, $0.shortName) })
        #expect(short["s-7f3a"] == "7f3a")
        #expect(short["s-21c9"] == "21c9")
        let odd = SessionInfo(id: "s-x", name: "custom", projectPath: "/p/notes", status: .idle, lastActivity: Fixtures.now, task: nil)
        model.apply(.event(seq: 41, .sessionUpdated(odd)))
        #expect(model.sessionRows.first { $0.id == "s-x" }?.shortName == "custom")
        let bare = SessionInfo(id: "s-y", name: "notes-", projectPath: "/p/notes", status: .idle, lastActivity: Fixtures.now, task: nil)
        model.apply(.event(seq: 42, .sessionUpdated(bare)))
        #expect(model.sessionRows.first { $0.id == "s-y" }?.shortName == "notes-")
    }

    @Test func sidebarListsEachProjectsSessions() throws {
        let model = Models.typical()
        let billing = try #require(model.sidebarProjects.first { $0.name == "billing-api" })
        #expect(billing.sessions.map(\.id) == ["s-21c9"])
        #expect(billing.sessions.first?.agent == .codex)
        let idle = try #require(model.sidebarProjects.first { $0.name == "ingest-worker" })
        #expect(idle.sessions.isEmpty)
    }

    @Test func sidebarSessionsIgnoreTheSearch() throws {
        let model = Models.typical()
        model.query = "nothing-matches-this"
        #expect(model.sessionRows.isEmpty)
        #expect(try #require(model.sidebarProjects.first { $0.name == "atelier" }).sessions.count == 1)
    }

    @Test func sessionsOutsideTheScannedProjectsStillAppear() {
        let model = Models.typical()
        let stray = SessionInfo(
            id: "s-0dd", name: "scratch-0dd", projectPath: "/tmp/scratch", status: .idle,
            lastActivity: Fixtures.now, task: nil, agent: .codex
        )
        model.apply(.event(seq: 40, .sessionUpdated(stray)))
        let project = model.sidebarProjects.first { $0.id == "/tmp/scratch" }
        #expect(project?.name == "scratch")
        #expect(project?.sessions.map(\.id) == ["s-0dd"])
    }

    @Test func badgeStyles() {
        #expect(AgentBadge.style(for: .claude) == (label: "Claude", symbol: "asterisk", tone: .violet))
        #expect(
            AgentBadge.style(for: .codex)
                == (label: "Codex", symbol: "chevron.left.forwardslash.chevron.right", tone: .teal)
        )
        // F7: an agent from a newer host is shown neutrally.
        #expect(AgentBadge.style(for: .unknown) == (label: "Agent", symbol: "questionmark", tone: .neutral))
    }

    /// Agent badges take identity tints, never a state colour.
    @Test func badgeTonesAreIdentityOnly() {
        let states: [ChipTone] = [.signal, .accent, .success, .danger]
        for agent in [AgentKind.claude, .codex, .unknown] {
            #expect(!states.contains(AgentBadge.style(for: agent).tone))
        }
    }

    /// Dots follow the status chip: amber waits, blue works, red failed, green done.
    @Test func sidebarDotsFollowTheStatusFamily() {
        #expect(SidebarSessionRow.dotColor(for: .waitingOnMe) == Palette.signal)
        #expect(SidebarSessionRow.dotColor(for: .errored) == Palette.danger)
        #expect(SidebarSessionRow.dotColor(for: .working) == Palette.accent)
        #expect(SidebarSessionRow.dotColor(for: .done) == Palette.success)
        for status in [SessionStatus.idle, .unknown] {
            #expect(SidebarSessionRow.dotColor(for: status) == Palette.textTertiary.opacity(0.5))
        }
    }

    @Test func aSidebarSessionOpensItInTheSessionsArea() {
        let model = Models.typical()
        let row = model.sessionRows[2]
        SidebarSessionRow(model: model, row: row, isSelected: false, isExpanded: false).open()
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == row.id)
    }
}
