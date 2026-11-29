import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// G3: the offline banner, queued chips and the link's quality, in dark and light.
@MainActor
@Suite(.snapshots(record: .missing))
struct OfflineViewTests {
    static let utc = TimeZone(identifier: "UTC")!

    /// The typical model, reconnecting, with one verdict queued and one message held.
    static func queued() -> AppModel {
        let model = Models.typical()
        model.apply(.reconnecting(attempt: 2))
        model.decide(id: Fixtures.id(1), verdict: .allow)
        model.sendText(sessionId: "s-9b10", text: "Also update the screenshots in the guide")
        return model
    }

    @Test func offlineBannerWithQueuedChips() {
        let model = Self.queued()
        let view = Canvas(alignment: .top) {
            VStack(spacing: 0) {
                ConnectionBanner(state: model.connection, hostLabel: "studio.local", offlineSince: Fixtures.now)
                QueuedActionsView(model: model)
            }
            .environment(\.timeZone, Self.utc)
        }
        assertAppearances(of: view, size: CGSize(width: 860, height: 200), named: "offline-banner-queue")
    }

    @Test func theWindowWhileOfflineWithACache() {
        let model = Self.queued()
        // The drop has lasted past the chip's delay: "Reconnecting…" shows over the content.
        model.link.droppedAt = Fixtures.now.addingTimeInterval(-LinkMemory.chipDelay)
        model.refreshReconnectChip()
        #expect(model.reconnectChip == .reconnecting)
        assertAppearances(
            of: ViewSnapshotTests.pinned(model, ViewSnapshotTests.studio).environment(\.timeZone, Self.utc),
            size: SnapshotSize.window, named: "offline-window")
    }

    @Test func aCardWhileTheLinkIsComingBack() {
        let model = Models.typical(connection: .reconnecting(attempt: 2))
        let view = Canvas {
            DecisionCard(model: model, card: model.cards[0], isSelected: true, isReplying: false, canDecide: model.canDecide)
        }
        assertAppearances(of: view, size: SnapshotSize.card, named: "card-queueing")
    }

    @Test func theMenuBarAfterAFailedConnection() {
        let model = Models.typical(connection: .failed("Update Octopod on this Mac"))
        assertAppearances(of: Canvas(alignment: .top) { MenuBarView(model: model, onOpen: {}) }, size: SnapshotSize.menuBar, named: "menubar-failed")
    }

    @Test func connectionQuality() {
        let view = Canvas {
            VStack(alignment: .leading, spacing: 12) {
                ConnectionView(state: .connected, hostLabel: "studio.local", latency: .milliseconds(18))
                ConnectionView(state: .connected, hostLabel: "studio.local", latency: .milliseconds(240))
                ConnectionView(state: .connected, hostLabel: "studio.local", latency: .milliseconds(900))
            }
            .frame(width: 240)
        }
        assertAppearances(of: view, size: SnapshotSize.gallery, named: "connection-quality")
    }

    @Test func qualityThresholdsAndLabels() {
        #expect(LinkQuality(latency: .microseconds(200)).label == "<1 ms")
        #expect(LinkQuality(latency: .milliseconds(42)) .label == "42 ms")
        #expect(LinkQuality(latency: .milliseconds(42)).tone == .good)
        #expect(LinkQuality(latency: .milliseconds(150)).tone == .pending)
        #expect(LinkQuality(latency: .milliseconds(500)).tone == .bad)
        #expect(LinkQuality(latency: .milliseconds(500)).strength == 0.33)
    }

    @Test func theOfflineLineUsesA24HourClock() {
        let date = Date(timeIntervalSince1970: 1_800_000_000) // 08:00 UTC
        #expect(ConnectionDescription.offlineLine(since: date, timeZone: Self.utc) == "Offline — showing cached state from 08:00")
        let prague = TimeZone(identifier: "Europe/Prague")!
        #expect(ConnectionDescription.offlineLine(since: date.addingTimeInterval(40 * 60), timeZone: prague)
            == "Offline — showing cached state from 09:40")
    }

    @Test func aChipTakesItsActionBack() {
        let model = Self.queued()
        let chip = QueuedActionChip(model: model, action: model.queuedActions[0])
        chip.cancel()
        #expect(model.queuedActions.isEmpty)
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
    }
}
