import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// A queued message below the conversation: just sent, and unmatched for five minutes.
@MainActor
@Suite(.snapshots(record: .missing))
struct QueuedBubbleSnapshotTests {
    static let fresh = QueuedBubbleModel(
        id: Fixtures.id(1), text: "Also check /blog and the pricing page",
        queuedAt: TimelineFixtures.at(60), isStale: false)
    static let stale = QueuedBubbleModel(
        id: Fixtures.id(2), text: "Then open a PR", queuedAt: TimelineFixtures.at(0), isStale: true)

    @Test func queuedAndStaleBubblesBelowTheConversation() {
        let list = ConversationList(
            rows: TimelineFixtures.rows(TimelineFixtures.short),
            hasEarlier: false,
            follow: .following,
            queued: [Self.stale, Self.fresh],
            onShowEarlier: {}
        )
        assertAppearances(
            of: list.background(ConversationSnapshotTests.backdrop), size: CGSize(width: 960, height: 560),
            named: "conversation-queued")
    }

    @Test func theStaleBubbleOpensTheTerminal() {
        var opened = 0
        let bubble = QueuedBubble(message: Self.stale, agentName: "Codex", onOpenTerminal: { opened += 1 })
        bubble.onOpenTerminal()
        #expect(opened == 1)
    }
}
