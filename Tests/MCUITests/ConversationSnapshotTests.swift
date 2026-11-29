import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The session view's conversation: bubbles, tool strips, the detail popover, the list.
@MainActor
struct ConversationSnapshotTests {
    static let rowSize = CGSize(width: 880, height: 200)

    static var backdrop: some View {
        RadialGradient(colors: [Layers.glow, .clear], center: .top, startRadius: 0, endRadius: 520)
            .background(Palette.canvas)
    }

    @Test func userBubble() {
        let row = TimelineFixtures.rows(TimelineFixtures.toolHeavy)[0]
        assertAppearances(of: Canvas { TimelineRowView(row: row) }, size: Self.rowSize, named: "user-bubble")
    }

    @Test func assistantBubble() {
        let row = TimelineFixtures.rows(TimelineFixtures.toolHeavy)[3]
        assertAppearances(of: Canvas { TimelineRowView(row: row) }, size: Self.rowSize, named: "assistant-bubble")
    }

    @Test func toolStripWithEveryStatus() {
        let row = TimelineFixtures.rows(TimelineFixtures.toolHeavy)[2]
        assertAppearances(
            of: Canvas { TimelineRowView(row: row, expansion: .expanded) },
            size: CGSize(width: 640, height: 160),
            named: "tool-strip"
        )
    }

    @Test func editDetail() {
        assertAppearances(
            of: Canvas { ToolDetailView(call: TimelineFixtures.call("toolu-edit")).background(Palette.surface) },
            size: CGSize(width: 560, height: 260),
            named: "tool-detail-edit"
        )
    }

    @Test func outputDetailsAndASummaryOnlyOne() {
        assertAppearances(
            of: Canvas {
                VStack(spacing: 16) {
                    ToolDetailView(call: TimelineFixtures.call("toolu-test")).background(Palette.surface)
                    ToolDetailView(call: ToolCallRow(TimelineFixtures.runningLint)).background(Palette.surface)
                }
            },
            size: CGSize(width: 560, height: 480),
            named: "tool-detail-output"
        )
    }

    /// Capsules draw the store's sanitized `ToolCallRow`; bubble text is sanitized by the store.
    @Test func hostileToolCall() {
        let rows = TimelineFixtures.rows(Array(TimelineFixtures.hostile[2...2]))
        assertAppearances(of: Canvas { TimelineRowView(row: rows[0], expansion: .expanded) }, size: CGSize(width: 480, height: 100), named: "hostile-tool")
    }

    @Test func fullList() {
        let list = ConversationList(
            rows: TimelineFixtures.rows(TimelineFixtures.toolHeavy),
            hasEarlier: false,
            follow: .following,
            onShowEarlier: {}
        )
        assertAppearances(of: list.background(Self.backdrop), size: CGSize(width: 960, height: 720), named: "conversation")
    }

    @Test func scrolledBackWithEarlierAndNewItems() {
        let list = ConversationList(
            rows: TimelineFixtures.rows(TimelineFixtures.short),
            hasEarlier: true,
            follow: TailFollowInput(
                follower: TailFollowerMotionTests.behind(by: 3), showsKeys: true, onScroll: { _, _ in }, onJumpToLatest: {}),
            agentName: "Codex",
            onShowEarlier: {}
        )
        assertAppearances(of: list.background(Self.backdrop), size: CGSize(width: 960, height: 400), named: "conversation-scrolled")
    }
}
