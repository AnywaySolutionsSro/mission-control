import AppKit
import MCHost
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// G6: the "Needs you" queue and its settings, dark and light, plus their actions.
@MainActor
@Suite(.snapshots(record: .missing))
struct AttentionViewTests {
    static let studio = HostAddress("studio.local")

    @Test func mixedQueue() {
        let model = AttentionFixtures.model()
        let seen = model.attention.items.first { $0.kind == .finished }!
        model.attention.markSeen(seen.id)
        assertAppearances(
            of: RootView(model: model, terminalHost: Self.studio, sidebar: SidebarLayout(isPinned: true)),
            size: SnapshotSize.window, named: "needs-you-mixed"
        )
    }

    @Test func otherFilterHidesApprovals() {
        let model = AttentionFixtures.model()
        model.attention.filter = .other
        assertAppearances(
            of: RootView(model: model, terminalHost: Self.studio),
            size: SnapshotSize.window, named: "needs-you-other"
        )
    }

    /// Every kind's card: icon and colour.
    @Test func everyKind() {
        let model = AttentionFixtures.model()
        let items = AttentionKind.allCases.filter { $0 != .approval }.map { kind in
            AttentionItem(
                id: kind.rawValue, kind: kind, sessionId: "s-1", sessionName: "atelier-7f3a", projectName: "atelier",
                since: Fixtures.ago(300), raisedAt: Fixtures.ago(300),
                reason: AttentionDerivation.reason(kind, session: AttentionFixtures.session("s-1", .idle, age: 1), stuckAfter: 600),
                decisionId: nil, isSeen: kind == .stuck, searchKey: ""
            )
        }
        let gallery = Canvas(alignment: .topLeading) {
            VStack(spacing: Metrics.sm) {
                AttentionFilterBar(queue: model.attention)
                ForEach(items) { AttentionCard(model: model, item: $0) }
            }
        }
        assertAppearances(of: gallery, size: CGSize(width: 760, height: 660), named: "needs-you-kinds")
    }

    @Test func notificationSettings() throws {
        let scratch = ScratchDefaults()
        let settings = AttentionSettings(preferences: AppPreferences(defaults: scratch.defaults))
        settings.setNotifies(.stuck, false)
        let view = Canvas(alignment: .topLeading) {
            AttentionNotificationCard(settings: settings)
        }
        assertAppearances(of: view, size: CGSize(width: 620, height: 760), named: "needs-you-settings")
    }

    // MARK: Actions

    @Test func cardButtonsOpenAndDismiss() {
        let model = AttentionFixtures.model()
        let errored = model.attention.items.first { $0.kind == .errored }!
        AttentionCard(model: model, item: errored).open()
        #expect(model.selection.sessionId == "s-e5d2")
        let finished = model.attention.items.first { $0.kind == .finished }!
        AttentionCard(model: model, item: finished).dismiss()
        #expect(model.attention.item(id: finished.id) == nil)
    }

    @Test func filterButtonsChooseTheirFilter() {
        let queue = AttentionFixtures.model().attention
        AttentionFilterButton(queue: queue, filter: .other).choose()
        #expect(queue.filter == .other)
    }

    @Test func settingsSwitchesReadAndWrite() {
        let scratch = ScratchDefaults()
        let settings = AttentionSettings(preferences: AppPreferences(defaults: scratch.defaults))
        let card = AttentionNotificationCard(settings: settings)
        let finished = card.isOn(.finished)
        #expect(finished.wrappedValue)
        finished.wrappedValue = false
        #expect(!settings.notifies(.finished))
        #expect(card.minutes.wrappedValue == 10)
        card.minutes.wrappedValue = 15
        #expect(settings.stuckMinutes == 15)
        #expect(AttentionKind.allCases.allSatisfy { !AttentionKindText.detail($0).isEmpty })
    }

    @Test func ntfySwitchesEditTheDraft() {
        final class Box { var draft = HostSettingsDraft(ntfyEnabled: true, ntfyServer: "https://ntfy.sh", ntfyTopic: "mc-x", projectRoots: []) }
        let box = Box()
        let rows = NtfyKindRows(draft: Binding(get: { box.draft }, set: { box.draft = $0 }))
        let finished = rows.isOn(.finished)
        #expect(!finished.wrappedValue)
        finished.wrappedValue = true
        #expect(box.draft.ntfyKinds.contains(.finished))
        rows.isOn(.approval).wrappedValue = false
        #expect(!box.draft.ntfyKinds.contains(.approval))
        let view = Canvas(alignment: .topLeading) { NtfyKindRows(draft: .constant(box.draft)) }
        assertAppearances(of: view, size: CGSize(width: 520, height: 420), named: "needs-you-ntfy-kinds")
    }

    @Test func theShellWiresTogglesAndTheStuckThreshold() async throws {
        let rig = try ShellRig()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
        rig.store.save(role: .client, clientConfig: config)
        let shell = AppShell(environment: rig.environment())
        shell.settings.attention.setNotifies(.finished, false)
        shell.settings.attention.setStuckMinutes(12)
        let router = try #require(shell.notifications)
        #expect(!router.kindEnabled(.finished))
        #expect(router.kindEnabled(.errored))
        #expect(shell.model.attention.stuckAfter() == 720)
        shell.settings.showsNotifications = false
        let page = NotificationSettingsPage(settings: shell.settings, host: nil)
        #expect(renderPNG(NSHostingController(rootView: page), size: SettingsView.size) != nil)
        await shell.shutdown()
    }

    @Test func styleCoversEveryKind() {
        for kind in AttentionKind.allCases {
            #expect(!AttentionStyle.symbol(kind).isEmpty)
            _ = AttentionStyle.color(kind)
            _ = AttentionStyle.soft(kind)
        }
    }
}
