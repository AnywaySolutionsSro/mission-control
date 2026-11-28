import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SessionRailTests {
    static let sessions: [SessionRowModel] = [
        NowFixtures.row("s-7f3a", project: "atelier", status: .working),
        NowFixtures.row("s-21c9", project: "mission-control", status: .waitingOnMe, agent: .codex),
        NowFixtures.row("s-9b2e", project: "unlighthouse", status: .idle),
        NowFixtures.row("s-4d10", project: "billing", status: .waitingOnMe),
        NowFixtures.row("s-88aa", project: "docs", status: .done, agent: .codex),
        NowFixtures.row("s-0c3f", project: "storefront", status: .errored, agent: .unknown),
    ]

    @Test func initialsTakeTheFirstLetterOfTwoWords() {
        #expect(SessionRailTile.initials(of: "atelier-7f3a") == "A7")
        #expect(SessionRailTile.initials(of: "mission control 21c9") == "MC")
        #expect(SessionRailTile.initials(of: "atelier") == "AT")
        #expect(SessionRailTile.initials(of: "x") == "X")
        #expect(SessionRailTile.initials(of: "--") == "?")
        #expect(SessionRailTile.initials(of: "") == "?")
    }

    @Test func tilesTintByAgentAndSelection() {
        #expect(SessionRailTile.ink(agent: .claude, isSelected: false) == Palette.violet)
        #expect(SessionRailTile.ink(agent: .codex, isSelected: false) == Palette.teal)
        #expect(SessionRailTile.ink(agent: .codex, isSelected: true) == Palette.accent)
        #expect(SessionRailTile.rest(isSelected: false) == Palette.neutralSoft)
        #expect(SessionRailTile.rest(isSelected: true) == .clear)
    }

    @Test func theTooltipNamesTheSession() {
        #expect(SessionRailTile.tooltip(for: Self.sessions[1]) == "mission-control-21c9 · Codex · waiting on you")
    }

    @Test func buttonsCallBack() {
        var selected: [String] = []
        var shown = 0
        let rail = SessionRail(
            sessions: Self.sessions,
            selectedID: nil,
            onSelect: { selected.append($0) },
            onShowList: { shown += 1 }
        )
        rail.showList()
        SessionRailTile(row: Self.sessions[2], isSelected: false, onSelect: rail.onSelect).select()
        #expect(shown == 1)
        #expect(selected == ["s-9b2e"])
    }

    @Test func sixSessions() {
        let size = CGSize(width: 108, height: 520)
        let rail = SessionRail(sessions: Self.sessions, selectedID: "s-7f3a", onSelect: { _ in }, onShowList: {})
            .padding(Metrics.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)
            .environment(\.sidebarHoverPreview, [.session("s-9b2e")])
        assertAppearances(of: rail, size: size, named: "six")
    }
}
