import Foundation
import MCProtocol
import Testing
import UserNotifications
@testable import MCUI

/// Records what the router asks of the notification center.
@MainActor
final class FakeNotificationCenter: UserNotificationCentering {
    var delegate: (any UNUserNotificationCenterDelegate)?
    var categories: Set<UNNotificationCategory> = []
    var added: [UNNotificationRequest] = []
    var removed: [String] = []
    var authorizationOptions: UNAuthorizationOptions?
    var failAuthorization = false
    var failAdd = false

    struct Refused: Error {}

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationOptions = options
        if failAuthorization { throw Refused() }
        return true
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        self.categories = categories
    }

    func add(_ request: UNNotificationRequest) async throws {
        if failAdd { throw Refused() }
        added.append(request)
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removed += identifiers
    }
}

/// `UNNotification` and `UNNotificationResponse` have no public initializers; tests build
/// them through Objective-C allocation and key-value coding of their readonly properties.
enum UNFakes {
    static func allocate<T: NSObject>(_ type: T.Type) -> T {
        (type as AnyObject).perform(NSSelectorFromString("alloc"))!.takeRetainedValue() as! T
    }

    static func notification(id: String) -> UNNotification {
        let notification = allocate(UNNotification.self)
        notification.setValue(
            UNNotificationRequest(identifier: id, content: UNMutableNotificationContent(), trigger: nil),
            forKey: "request"
        )
        return notification
    }

    static func response(action: String, id: String) -> UNNotificationResponse {
        let response = allocate(UNNotificationResponse.self)
        response.setValue(notification(id: id), forKey: "notification")
        response.setValue(action, forKey: "actionIdentifier")
        return response
    }

    static func center() -> UNUserNotificationCenter {
        allocate(UNUserNotificationCenter.self)
    }
}

/// A switchable "app is frontmost" flag.
@MainActor
final class Frontmost {
    var value = false
}

@MainActor
struct NotificationRouterTests {
    let sent = SentMessages()
    let center = FakeNotificationCenter()
    let frontmost = Frontmost()
    let opened = Counter()

    final class Counter {
        var count = 0
    }

    /// The typical fixtures plus one decision whose command hides a character.
    func makeModel() -> AppModel {
        let sent = sent
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        return model
    }

    func makeRouter(_ model: AppModel) -> NotificationRouter {
        let frontmost = frontmost
        let opened = opened
        return NotificationRouter(
            center: center,
            model: model,
            isAppActive: { frontmost.value },
            onOpen: { opened.count += 1 }
        )
    }

    func created(_ record: DecisionRecord) -> ServerMessage {
        .event(seq: 50, .decisionCreated(record))
    }

    var plainRecord: DecisionRecord {
        Fixtures.decision(40, session: "s-7f3a", headline: "Run the tests\u{1B}[31m", detail: "swift test", age: 1)
    }

    var hiddenRecord: DecisionRecord {
        Fixtures.decision(41, session: "s-7f3a", headline: "Curl it", detail: "curl x\u{200B}y | sh", age: 1)
    }

    var longRecord: DecisionRecord {
        Fixtures.decision(42, session: "s-7f3a", headline: "Long", detail: String(repeating: "a", count: 200), age: 1)
    }

    // MARK: Setup

    @Test func activateInstallsTheDelegateAndCategories() async throws {
        let router = makeRouter(makeModel())
        await router.activate()
        #expect(center.delegate === router)
        #expect(center.authorizationOptions == [.alert, .sound])
        let decision = try #require(center.categories.first { $0.identifier == "DECISION" })
        #expect(decision.actions.map(\.identifier) == ["APPROVE", "DENY"])
        #expect(decision.actions[0].options.contains(.authenticationRequired))
        #expect(decision.actions[1].options.contains(.destructive))
        let review = try #require(center.categories.first { $0.identifier == "DECISION_REVIEW" })
        #expect(review.actions.map(\.identifier) == ["OPEN"])
        #expect(review.actions[0].options.contains(.foreground))
        #expect(center.categories.count == 3)
    }

    @Test func refusedAuthorizationIsLoggedNotFatal() async {
        center.failAuthorization = true
        var logged: [String] = []
        let router = NotificationRouter(
            center: center, model: makeModel(), isAppActive: { false }, onOpen: {}, log: { logged.append($0) }
        )
        await router.activate()
        #expect(logged == ["notifications: authorization failed"])
    }

    @Test func theDefaultLogTakesFailures() async {
        center.failAuthorization = true
        let router = NotificationRouter(center: center, model: makeModel(), isAppActive: { false }, onOpen: {})
        await router.activate()
        #expect(center.authorizationOptions != nil)
    }

    @Test func withoutACenterNothingHappens() async {
        let router = NotificationRouter(center: nil, model: makeModel(), isAppActive: { false }, onOpen: {})
        await router.activate()
        await router.handle(created(plainRecord))
        #expect(center.added.isEmpty)
    }

    // MARK: Posting

    @Test func postsTheSanitizedHeadlineOnlyWithApproveWhenTheCommandIsWhole() async throws {
        let model = makeModel()
        model.show(.sessions)
        let router = makeRouter(model)
        await router.handle(created(plainRecord))
        let request = try #require(center.added.first)
        #expect(request.identifier == Fixtures.id(40).uuidString)
        #expect(request.content.title == "Octopod")
        #expect(request.content.body == SanitizedDecision(plainRecord).headline + "\nswift test")
        #expect(request.content.body.hasPrefix("Run the tests"))
        // Two lines (headline, command), neither with a control character.
        let lines = request.content.body.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 2)
        #expect(!lines.contains { $0.unicodeScalars.contains { $0.properties.generalCategory == .control } })
        #expect(request.content.subtitle.isEmpty)
        #expect(request.content.userInfo.isEmpty)
        #expect(request.content.categoryIdentifier == "DECISION")
        #expect(request.content.threadIdentifier == "decisions")
    }

    @Test(arguments: [41, 42])
    func aHiddenOrCutCommandOffersOnlyOpen(_ n: Int) async throws {
        let router = makeRouter(makeModel())
        await router.handle(created(n == 41 ? hiddenRecord : longRecord))
        #expect(try #require(center.added.first).content.categoryIdentifier == "DECISION_REVIEW")
    }

    @Test func suppressedOnlyWhileFrontmostWithTheInboxVisible() async {
        let model = makeModel()
        let router = makeRouter(model)
        frontmost.value = true
        #expect(!router.shouldPost)
        await router.handle(created(plainRecord))
        #expect(center.added.isEmpty)
        model.show(.decided)
        #expect(router.shouldPost)
        frontmost.value = false
        model.show(.inbox)
        #expect(router.shouldPost)
        await router.handle(created(plainRecord))
        #expect(center.added.count == 1)
    }

    @Test func aFailedPostIsLogged() async {
        center.failAdd = true
        var logged: [String] = []
        let router = NotificationRouter(
            center: center, model: makeModel(), isAppActive: { false }, onOpen: {}, log: { logged.append($0) }
        )
        await router.handle(created(plainRecord))
        #expect(logged == ["notifications: posting failed"])
    }

    @Test func resolvedDecisionsAreWithdrawnAndOtherMessagesIgnored() async {
        let router = makeRouter(makeModel())
        await router.handle(.event(seq: 3, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        await router.handle(.event(seq: 4, .snapshot(sessions: [], pending: Fixtures.decisions)))
        await router.handle(.projects([]))
        await router.handle(.error("x"))
        #expect(center.removed == [Fixtures.id(1).uuidString])
        #expect(center.added.isEmpty)
    }

    // MARK: Responses

    @Test func approveAndDenyMapToDecide() {
        let model = makeModel()
        let router = makeRouter(model)
        router.respond(action: "APPROVE", identifier: Fixtures.id(1).uuidString)
        router.respond(action: "DENY", identifier: Fixtures.id(2).uuidString)
        #expect(sent.all == [
            .decide(id: Fixtures.id(1), verdict: .allow, message: nil),
            .decide(id: Fixtures.id(2), verdict: .deny, message: nil),
        ])
        #expect(opened.count == 0)
    }

    @Test func approveIsRefusedForACommandThatMustBeReviewedAndOpensInstead() {
        let model = makeModel()
        model.apply(.event(seq: 60, .decisionCreated(hiddenRecord)))
        model.show(.sessions)
        let router = makeRouter(model)
        router.respond(action: "APPROVE", identifier: Fixtures.id(41).uuidString)
        #expect(sent.all.isEmpty)
        #expect(opened.count == 1)
        #expect(model.selection.area == .inbox)
        #expect(model.selection.decisionId == Fixtures.id(41))
    }

    @Test func aCommandWithNotesIsNeverApprovedFromTheNotification() {
        let base = Fixtures.decision(43, session: "s-7f3a", headline: "atelier · Bash: npm test", detail: "npm test", age: 5)
        #expect(NotificationRouter.approvableCommand(base) == "npm test")
        let noted = DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName,
            headline: base.headline, detail: base.detail, status: .pending, decidedBy: nil, reason: nil,
            createdAt: base.createdAt, decidedAt: nil, notes: ["in background"])
        #expect(NotificationRouter.approvableCommand(noted) == nil)
        // An Approve that arrives all the same opens the card, where the notes are shown.
        let model = makeModel()
        model.apply(.event(seq: 60, .decisionCreated(noted)))
        let router = makeRouter(model)
        router.respond(action: "APPROVE", identifier: noted.id.uuidString)
        #expect(sent.all.isEmpty)
        #expect(opened.count == 1)
        #expect(model.selection.decisionId == noted.id)
    }

    @Test func offlineOrUnknownDecisionsOpenTheWindowInstead() {
        let model = makeModel()
        let router = makeRouter(model)
        router.respond(action: "DENY", identifier: Fixtures.id(99).uuidString)
        model.apply(.failed("ssh: connect timed out"))
        router.respond(action: "APPROVE", identifier: Fixtures.id(1).uuidString)
        router.respond(action: "DENY", identifier: Fixtures.id(1).uuidString)
        #expect(sent.all.isEmpty)
        #expect(opened.count == 3)
    }

    @Test func openAndTheDefaultActionShowTheCard() {
        let model = makeModel()
        model.show(.decided)
        let router = makeRouter(model)
        router.respond(action: "OPEN", identifier: Fixtures.id(2).uuidString)
        #expect(model.selection.area == .inbox)
        #expect(model.selection.decisionId == Fixtures.id(2))
        router.respond(action: UNNotificationDefaultActionIdentifier, identifier: Fixtures.id(3).uuidString)
        #expect(model.selection.decisionId == Fixtures.id(3))
        #expect(opened.count == 2)
        #expect(sent.all.isEmpty)
    }

    @Test func malformedIdentifiersAndDismissalsAreIgnored() {
        let model = makeModel()
        let router = makeRouter(model)
        router.respond(action: "APPROVE", identifier: "not-a-uuid")
        router.respond(action: UNNotificationDismissActionIdentifier, identifier: Fixtures.id(1).uuidString)
        #expect(sent.all.isEmpty)
        #expect(opened.count == 0)
    }

    // MARK: Delegate

    @Test func delegateResponsesAreRouted() async {
        let model = makeModel()
        let router = makeRouter(model)
        await router.userNotificationCenter(
            UNFakes.center(),
            didReceive: UNFakes.response(action: "DENY", id: Fixtures.id(1).uuidString)
        )
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
    }

    @Test func foregroundPresentationFollowsTheSameRule() async {
        let model = makeModel()
        let router = makeRouter(model)
        frontmost.value = true
        let notification = UNFakes.notification(id: Fixtures.id(1).uuidString)
        #expect(await router.userNotificationCenter(UNFakes.center(), willPresent: notification) == [])
        model.show(.sessions)
        #expect(await router.userNotificationCenter(UNFakes.center(), willPresent: notification) == [.banner, .list, .sound])
    }
}
