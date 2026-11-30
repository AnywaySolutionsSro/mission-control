import AppKit
import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The link's sign while it drops (spec §7a row 3, §8a.1): quiet, late, and gone without a
/// word; the banner is kept for a Studio never reached and a link that failed for good.
@MainActor
@Suite(.timeLimit(.minutes(15)), .snapshots(record: .missing))
struct ReconnectChipTests {
    @Test func theChipIsQuietAndLate() {
        let host = FlakyHost()
        let model = host.model
        _ = model.focusComposer()
        let focusBefore = model.focus.current
        host.drop()
        #expect(model.reconnectChip == nil)
        host.advance(0.9)
        #expect(model.reconnectChip == nil)
        host.advance(0.2)
        #expect(model.reconnectChip == .reconnecting)
        // Another failed attempt does not start the delay again.
        model.apply(.reconnecting(attempt: 2))
        #expect(model.reconnectChip == .reconnecting)
        host.restore()
        #expect(model.reconnectChip == nil)
        #expect(model.toast == nil)
        #expect(model.focus.current == focusBefore)
    }

    @Test func connectedWithoutASnapshotSaysSyncingWhileMessagesWait() {
        let host = FlakyHost()
        let model = host.model
        // Back without anything waiting: no chip.
        host.drop()
        model.apply(.connected)
        #expect(model.reconnectChip == nil)
        host.restore()
        host.drop()
        host.type("held")
        model.apply(.connected)
        #expect(model.reconnectChip == .syncing)
        // A message typed now waits too, and says so.
        model.setComposerDraft("more", for: FlakyHost.session)
        model.sendComposer()
        #expect(model.reconnectChip == .syncing)
        // Down again: the drop's own chip, late as ever.
        model.apply(.reconnecting(attempt: 1))
        #expect(model.reconnectChip == nil)
        host.advance(LinkMemory.chipDelay)
        #expect(model.reconnectChip == .reconnecting)
        host.restore()
        #expect(model.reconnectChip == nil)
        #expect(host.agentUserLines == ["held", "more"])
        #expect(ReconnectChipView.text(for: .syncing) == "Syncing…")
        #expect(ReconnectChipView.text(for: .reconnecting) == "Reconnecting…")
    }

    @Test func aBlipShowsNothing() {
        let host = FlakyHost()
        host.drop()
        host.advance(0.5)
        host.restore()
        host.advance(1)
        #expect(host.model.reconnectChip == nil)
        // The clock's tick shows a due chip too, and only a due one.
        host.drop()
        host.clock.advance(0.5)
        host.model.tick()
        #expect(host.model.reconnectChip == nil)
        host.clock.advance(0.5)
        host.model.tick()
        #expect(host.model.reconnectChip == .reconnecting)
    }

    @Test func theBannerIsForAStudioNeverReachedAndAFailedLink() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.link.schedule = { _, _ in Issue.record("no chip before the first live link") }
        #expect(model.showsConnectionBanner)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.showsConnectionBanner)
        #expect(model.reconnectChip == nil)
        model.apply(.connected)
        #expect(!model.showsConnectionBanner)
        model.link.schedule = { _, _ in }
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.showsConnectionBanner)
        model.apply(.failed("Update Octopod on this Mac"))
        #expect(model.showsConnectionBanner)
        #expect(model.reconnectChip == nil)
        // A banner told it not to show draws nothing, whatever the state.
        let quiet = ConnectionBanner(state: .reconnecting(attempt: 1), hostLabel: "studio.local", isShown: false)
        #expect(quiet.isShown == false)
    }

    @Test func wakeAndNetworkChangeReconnectAtOnceWithoutAChip() {
        // The client's triggers cut the backoff (`ReconnectReplayTests`); a link back within
        // the chip's delay shows nothing.
        let host = FlakyHost()
        host.drop()
        host.advance(LinkMemory.chipDelay / 2)
        host.restore()
        host.advance(LinkMemory.chipDelay)
        #expect(host.model.reconnectChip == nil)
    }

    @Test func aDropClearsWhatWaitsOnTheStudiosAnswer() {
        let host = FlakyHost()
        let sources = host.model.projectSources
        sources.pendingRemoval = (ProjectSource(path: "/Users/someone/code/demo"), true)
        sources.queuedAdd = "/Users/someone/code/demo"
        host.drop()
        #expect(sources.pendingRemoval == nil)
        #expect(sources.queuedAdd == nil)
    }

    // MARK: Snapshots

    @Test func reconnectChip() {
        let view = Canvas(alignment: .top) {
            VStack(spacing: 0) {
                ReconnectChipView(chip: .reconnecting)
                ReconnectChipView(chip: .syncing)
            }
        }
        assertAppearances(of: view, size: CGSize(width: 360, height: 90), named: "reconnect-chip")
        #expect(ReconnectChipView.text == "Reconnecting…")
    }

    @Test func heldSend() {
        let sends = [
            HeldSend(id: Fixtures.id(1), sessionId: "s-1", text: "Also update the screenshots in the guide", heldAt: Fixtures.now),
            HeldSend(id: Fixtures.id(2), sessionId: "s-1", text: "and run the tests\nafter that", heldAt: Fixtures.now),
        ]
        let view = Canvas(alignment: .bottom) { HeldSendsView(sends: sends) { _ in } }
        assertAppearances(of: view, size: CGSize(width: 720, height: 150), named: "held-send")
    }
}
