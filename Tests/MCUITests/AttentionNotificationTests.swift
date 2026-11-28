import Foundation
import MCProtocol
import Testing
import UserNotifications
@testable import MCUI

/// G6: macOS notifications for every kind of attention, per-kind toggles and coalescing.
@MainActor
struct AttentionNotificationTests {
    let center = FakeNotificationCenter()
    let frontmost = Frontmost()
    let opened = NotificationRouterTests.Counter()

    final class Kinds {
        var off: Set<AttentionKind> = []
    }

    let kinds = Kinds()

    func makeRouter(_ model: AppModel, center: FakeNotificationCenter? = nil, log: @escaping @MainActor (String) -> Void = { _ in }) -> NotificationRouter {
        let frontmost = frontmost
        let opened = opened
        let kinds = kinds
        return NotificationRouter(
            center: center ?? self.center,
            model: model,
            isAppActive: { frontmost.value },
            onOpen: { opened.count += 1 },
            kindEnabled: { !kinds.off.contains($0) },
            log: log
        )
    }

    func item(_ kind: AttentionKind, session: String = "s-1", raisedAt: Date = Fixtures.now) -> AttentionItem {
        AttentionItem(
            id: "\(kind.rawValue):\(session):\(Int(raisedAt.timeIntervalSince1970))", kind: kind, sessionId: session,
            sessionName: "proj-\(session)", projectName: "proj", since: raisedAt, raisedAt: raisedAt,
            reason: "Finished its turn", decisionId: kind == .approval ? Fixtures.id(1) : nil, isSeen: false, searchKey: ""
        )
    }

    @Test func eachKindPostsItsOwnHeadlineWithAnOpenAction() async throws {
        let router = makeRouter(AttentionFixtures.model())
        await router.attentionChanged(arrived: [item(.finished)], departed: [])
        let request = try #require(center.added.first)
        #expect(request.identifier == "attention.finished:s-1:\(Int(Fixtures.now.timeIntervalSince1970))")
        #expect(request.content.title == "Turn finished")
        #expect(request.content.body == "proj · proj-s-1\nFinished its turn")
        #expect(request.content.categoryIdentifier == "ATTENTION")
        #expect(request.content.threadIdentifier == "attention")
        let category = NotificationRouter.attentionCategoryDefinition
        #expect(category.actions.map(\.identifier) == ["OPEN"])
        #expect(NotificationRouter.categories.contains(category))
    }

    @Test func approvalsKeepTheirOwnPathAndAreNeverPostedTwice() async {
        let router = makeRouter(AttentionFixtures.model())
        await router.attentionChanged(arrived: [item(.approval)], departed: ["approval:\(Fixtures.id(1).uuidString)"])
        #expect(center.added.isEmpty)
        #expect(center.removed.isEmpty)
    }

    @Test func togglesSilenceAKind() async {
        kinds.off = [.finished]
        let router = makeRouter(AttentionFixtures.model())
        await router.attentionChanged(arrived: [item(.finished), item(.errored, session: "s-2")], departed: [])
        #expect(center.added.map(\.content.title) == ["Session errored"])
    }

    @Test func theApprovalToggleSilencesDecisionNotifications() async {
        kinds.off = [.approval]
        let router = makeRouter(Models.typical())
        let record = Fixtures.decision(40, session: "s-7f3a", headline: "Run", detail: "swift test", age: 1)
        await router.handle(.event(seq: 50, .decisionCreated(record)))
        #expect(center.added.isEmpty)
        kinds.off = []
        await router.handle(.event(seq: 51, .decisionCreated(record)))
        #expect(center.added.count == 1)
    }

    @Test func coalescesPerSessionAndKindForTwoMinutes() async {
        let router = makeRouter(AttentionFixtures.model())
        await router.attentionChanged(arrived: [item(.errored)], departed: [])
        await router.attentionChanged(arrived: [item(.errored, raisedAt: Fixtures.now.addingTimeInterval(60))], departed: [])
        await router.attentionChanged(arrived: [item(.question, raisedAt: Fixtures.now.addingTimeInterval(1))], departed: [])
        await router.attentionChanged(arrived: [item(.finished, raisedAt: Fixtures.now.addingTimeInterval(61))], departed: [])
        await router.attentionChanged(arrived: [item(.errored, session: "s-2")], departed: [])
        await router.attentionChanged(arrived: [item(.errored, raisedAt: Fixtures.now.addingTimeInterval(121))], departed: [])
        #expect(center.added.map(\.content.title) == ["Session errored", "Waiting on you", "Session errored", "Session errored"])
    }

    @Test func nothingWhileTheInboxIsInFrontOrNotificationsAreOff() async {
        frontmost.value = true
        let model = AttentionFixtures.model()
        let router = makeRouter(model)
        await router.attentionChanged(arrived: [item(.finished)], departed: [])
        #expect(center.added.isEmpty)
        let none = NotificationRouter(center: nil, model: model, isAppActive: { false }, onOpen: {})
        await none.attentionChanged(arrived: [item(.finished)], departed: ["finished:s-1:1"])
        #expect(center.added.isEmpty)
    }

    @Test func departedItemsLoseTheirNotification() async {
        let router = makeRouter(AttentionFixtures.model())
        await router.attentionChanged(arrived: [], departed: ["finished:s-1:1", "approval:x"])
        #expect(center.removed == ["attention.finished:s-1:1"])
    }

    @Test func aFailedPostIsLogged() async {
        center.failAdd = true
        var logged: [String] = []
        let router = makeRouter(AttentionFixtures.model(), log: { logged.append($0) })
        await router.attentionChanged(arrived: [item(.finished)], departed: [])
        #expect(logged == ["notifications: posting failed"])
    }

    @Test func clickingOpensTheItemAndDismissingDoesNothing() {
        let model = AttentionFixtures.model()
        let router = makeRouter(model)
        let errored = model.attention.items.first { $0.kind == .errored }!
        router.respond(action: UNNotificationDismissActionIdentifier, identifier: "attention." + errored.id)
        #expect(model.selection.area == .inbox)
        #expect(opened.count == 0)
        router.respond(action: UNNotificationDefaultActionIdentifier, identifier: "attention." + errored.id)
        #expect(model.selection == InboxSelection(area: .sessions, decisionId: nil, sessionId: "s-e5d2"))
        #expect(opened.count == 1)
        #expect(NotificationRouter.attentionId("0000") == nil)
    }

    @Test func theQueueDrivesNotificationsOnceActivated() async {
        let model = AttentionFixtures.model(sessions: [AttentionFixtures.session("a", .working, age: 1)], pending: [])
        let router = makeRouter(model)
        await router.activate()
        model.apply(.event(seq: 2, .sessionUpdated(AttentionFixtures.session("a", .errored, age: 0))))
        #expect(await eventually { center.added.count == 1 })
        model.apply(.event(seq: 3, .sessionUpdated(AttentionFixtures.session("a", .working, age: 0))))
        #expect(await eventually { center.removed.count == 1 })
    }
}
