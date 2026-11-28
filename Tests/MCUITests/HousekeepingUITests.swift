import AppKit
import MCHost
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

@MainActor
enum HousekeepingFixtures {
    static func item(_ kind: HousekeepingItem.Kind, _ path: String, _ bytes: Int64, safe: Bool, note: String) -> HousekeepingItem {
        HousekeepingItem(kind: kind, path: path, bytes: bytes, isSafe: safe, isAutomatic: safe, note: note)
    }

    static let items = [
        item(.worktree, "/Users/me/code/mission-control/.claude/worktrees/agent-a02b", 4_800_000_000, safe: true,
             note: "clean, merged into main, no session uses it"),
        item(.worktree, "/Users/me/code/mission-control/.claude/worktrees/agent-a7f4", 4_600_000_000, safe: false,
             note: "has uncommitted or untracked changes"),
        item(.buildFolder, "/Users/me/code/atelier/node_modules", 820_000_000, safe: true,
             note: "ignored by git (it can be built again), no session works here"),
        item(.scratchpad, "/private/tmp/claude-501/-Users-me-code-docs-site/4f1c", 12_000_000, safe: true,
             note: "a scratch folder of a session that ended over a week ago"),
        item(.unknown, "/Users/me/.cache/models\u{202E}", 9_000_000, safe: true, note: "from a newer Studio"),
    ]

    static let result = HousekeepingResult(
        at: Fixtures.ago(7_200), automatic: true, freedBytes: 9_400_000_000, cleaned: ["/a", "/b"], failed: ["/c: busy"])

    static func report(items: [HousekeepingItem] = items, complete: Bool = true, last: HousekeepingResult? = nil) -> HousekeepingReport {
        HousekeepingReport(
            scannedAt: Fixtures.ago(300), volumeTotalBytes: 2_000_000_000_000, volumeFreeBytes: 151_000_000_000, items: items,
            totals: [HousekeepingTotal(label: "Claude transcripts", path: "/t", bytes: 3_100_000_000)], isComplete: complete,
            lastCleanup: last)
    }

    static func proposal(_ n: Int, project: String = ThreadMessage.globalThread) -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(400 + n), projectPath: project, role: .supervisor,
            body: "Most of it is agent worktrees. These are safe to remove.", at: Fixtures.ago(30), ideaId: nil,
            action: .cleanUp(items: items))
    }
}

@MainActor
struct HousekeepingUITests {
    typealias H = HousekeepingFixtures
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    // MARK: Model

    @Test func aScanIsAskedForAndShown() throws {
        let model = makeModel()
        let card = HousekeepingCard(model: model)
        #expect(HousekeepingCard.note(model.housekeeping, now: Fixtures.now) == nil)
        card.scan()
        card.scan()
        #expect(sent.all == [.scanLeftovers])
        #expect(model.housekeeping.isWorking && !model.canKeepHouse)
        #expect(HousekeepingCard.note(model.housekeeping, now: Fixtures.now) == "working…")
        model.apply(.housekeeping(H.report(complete: false, last: H.result)))
        let shown = try #require(model.housekeeping.card)
        #expect(!model.housekeeping.isWorking)
        #expect(shown.headline == "5.6 GB can be freed safely · 151.0 GB free of 2000.0 GB · sizes are lower bounds")
        #expect(shown.rows.count == 5 && shown.safeRows.count == 3)
        // An item of a kind this version does not know is shown and never offered.
        #expect(shown.rows[4].kind == "Other" && !shown.rows[4].isSafe && !shown.rows[4].path.contains("\u{202E}"))
        #expect(shown.rows.map(\.kind).prefix(4) == ["Worktree", "Worktree", "Build folder", "Scratchpad"])
        #expect(shown.totals == ["Claude transcripts 3.1 GB"])
        #expect(shown.lastCleanup == "Automatically freed 9.4 GB (2 removed, 1 left alone)")
        #expect(HousekeepingCard.note(model.housekeeping, now: Fixtures.now) == "scanned 5m ago")
        #expect(HousekeepingRowModel.summary(Array(shown.safeRows.prefix(1))) == "1 item (4.8 GB)")
    }

    @Test func aCleanUpNeedsTheConfirmationThatListsIt() throws {
        let model = makeModel()
        let card = HousekeepingCard(model: model)
        card.cleanUp()
        model.confirmCleanup()
        #expect(!model.housekeeping.isConfirming && sent.all.isEmpty)
        model.apply(.housekeeping(H.report()))
        // Not confirmed yet: nothing is sent.
        model.confirmCleanup()
        #expect(sent.all.isEmpty)
        card.cleanUp()
        #expect(model.housekeeping.isConfirming)
        model.cancelCleanup()
        #expect(!model.housekeeping.isConfirming && sent.all.isEmpty)
        card.cleanUp()
        model.confirmCleanup()
        #expect(sent.all == [.cleanUpLeftovers(ids: [H.items[0].id, H.items[2].id, H.items[3].id])])
        #expect(model.housekeeping.isWorking && !model.housekeeping.isConfirming)

        model.apply(.housekeepingResult(HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 5_600_000_000, cleaned: ["/a"], failed: [])))
        #expect(model.toast?.message == "Freed 5.6 GB (1 removed)." && model.toast?.kind == .info)
        model.apply(.housekeepingResult(HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 0, cleaned: [], failed: ["/a: busy"])))
        #expect(model.toast?.message == "Freed 0 KB (0 removed, 1 left alone)." && model.toast?.kind == .error)

        // Nothing safe is left: an open confirmation closes, and there is nothing to clean.
        card.cleanUp()
        model.apply(.housekeeping(H.report(items: [H.items[1]])))
        #expect(!model.housekeeping.isConfirming)
        card.cleanUp()
        #expect(!model.housekeeping.isConfirming)
        // A dropped link ends the wait.
        card.scan()
        model.apply(.failed("no route"))
        #expect(!model.housekeeping.isWorking)
        card.scan()
        #expect(sent.all.count == 2)
    }

    @Test func aProposedCleanUpIsSentOnceOnTheUsersClick() throws {
        let model = Models.supervisorPanel(thread: [H.proposal(1)])
        let sent = sent
        model.onSend = { sent.record($0) }
        let bubble = try #require(model.supervisorPanel.thread.last)
        let proposal = try #require(bubble.cleanup)
        #expect(proposal.rows.map(\.id) == [H.items[0].id, H.items[2].id, H.items[3].id])
        let card = CleanupProposalCard(model: model, messageId: bubble.id, proposal: proposal)
        card.confirm()
        card.confirm()
        #expect(sent.all == [.cleanUpLeftovers(ids: proposal.rows.map(\.id))])
        #expect(model.housekeeping.confirmed == [bubble.id])

        // Only the supervisor's messages, and only with something safe in them.
        let mine = ThreadMessage(
            id: Fixtures.id(410), projectPath: ThreadMessage.globalThread, role: .user, body: "clean", at: Fixtures.now, ideaId: nil,
            action: .cleanUp(items: H.items))
        model.apply(.threadMessage(mine))
        #expect(model.supervisorPanel.thread.last?.cleanup == nil)
        #expect(CleanupProposalModel(.cleanUp(items: [H.items[1]])) == nil)
        #expect(CleanupProposalModel(.startSession(ideaId: nil, prompt: "x")) == nil)
        // In a project thread too.
        let page = Models.projectPage()
        page.apply(.threadMessage(H.proposal(2, project: ProjectFixtures.path)))
        #expect(page.projectPage?.thread.last?.cleanup?.rows.count == 3)
    }

    @Test func theSwitchIsOffUntilTheUserTurnsItOn() throws {
        let config = HostConfig(
            projectRoots: ["~/code"], ntfy: NtfyConfig(server: URL(string: "https://ntfy.sh")!, topic: "topic-0123456789abcdef", enabled: false),
            claudePath: "/c", tmuxPath: "/t")
        var draft = HostSettingsDraft(config)
        #expect(!draft.cleansAutomatically)
        #expect(draft.applied(to: config).housekeeping == nil)
        draft.cleansAutomatically = true
        let on = draft.applied(to: config)
        #expect(on.housekeeping == HousekeepingConfig(cleansAutomatically: true))
        #expect(HostSettingsDraft(on).cleansAutomatically)
        draft.cleansAutomatically = false
        #expect(draft.applied(to: on).housekeeping == HousekeepingConfig(cleansAutomatically: false))
    }

    @Test func anAutomaticCleanUpIsNotified() async {
        let model = makeModel()
        let center = FakeNotificationCenter()
        let router = NotificationRouter(center: center, model: model, isAppActive: { true }, onOpen: {})
        await router.handle(.housekeepingResult(HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 1, cleaned: ["/a"], failed: [])))
        #expect(center.added.isEmpty)
        await router.handle(.housekeepingResult(H.result))
        #expect(center.added.map(\.content.body) == ["Automatically freed 9.4 GB (2 removed, 1 left alone)."])
        #expect(center.added.first?.content.threadIdentifier == "housekeeping")
        center.failAdd = true
        await router.handle(.housekeepingResult(H.result))
        #expect(center.added.count == 1)
        await NotificationRouter(center: nil, model: model, isAppActive: { true }, onOpen: {}).handle(.housekeepingResult(H.result))
    }

    // MARK: Views

    @Test func theDashboardCardInEveryState() {
        let empty = makeModel()
        let scanned = makeModel()
        scanned.apply(.housekeeping(H.report(last: H.result)))
        let confirming = makeModel()
        confirming.apply(.housekeeping(H.report()))
        confirming.beginCleanup()
        let clean = makeModel()
        clean.apply(.housekeeping(H.report(items: [])))
        clean.scanLeftovers()
        let view = Canvas(alignment: .top) {
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 12) {
                    HousekeepingCard(model: empty)
                    HousekeepingCard(model: scanned)
                }
                VStack(spacing: 12) {
                    HousekeepingCard(model: clean)
                    HousekeepingCard(model: confirming)
                }
            }
        }
        assertAppearances(of: view, size: CGSize(width: 1240, height: 720), named: "housekeeping-card")
    }

    /// The supervisor's answer in the panel: the clean-up card before and after the click,
    /// and the same card in a project thread.
    @Test func theProposedCleanUpInThePanelAndTheThread() throws {
        let model = Models.supervisorPanel(thread: [H.proposal(1), H.proposal(2)])
        model.show(.dashboard)
        model.apply(.housekeeping(H.report()))
        let second = try #require(model.supervisorPanel.thread.last)
        model.confirmProposedCleanup(messageId: second.id, proposal: try #require(second.cleanup))
        model.apply(.housekeeping(H.report()))
        let window = RootView(model: model, terminalHost: nil, sidebar: SidebarLayout(isPinned: true))
        assertAppearances(of: window, size: SnapshotSize.window, named: "cleanup-panel")

        let page = Models.projectPage(state: ProjectFixtures.state(ideas: [], thread: [H.proposal(3, project: ProjectFixtures.path)]))
        let thread = Canvas(alignment: .top) {
            ProjectThreadView(model: page, page: page.projectPage!).frame(width: 620)
        }
        assertAppearances(of: thread, size: CGSize(width: 680, height: 420), named: "cleanup-thread")
    }

    @Test func theSettingsSwitch() {
        let view = Canvas(alignment: .top) {
            HousekeepingSettingsCard(draft: .constant(HostSettingsDraft(
                ntfyEnabled: false, ntfyServer: "https://ntfy.sh", ntfyTopic: "t", projectRoots: [])))
                .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 220), named: "housekeeping-settings")
    }
}
