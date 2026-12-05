import Foundation
import MCProtocol
import Testing
import UserNotifications
@testable import MCUI

/// Urgent suggestions notify, rarely (spec §17.3, ruling R40); everything else is silent.
@MainActor
struct SuggestionNotificationTests {
    typealias S = SuggestionFixtures

    final class Clock: @unchecked Sendable {
        var now = Fixtures.now
    }

    func defaults() -> UserDefaults {
        let name = "octopod-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func router(_ center: FakeNotificationCenter, model: AppModel = AppModel(), enabled: Bool = true,
                notices: SuggestionNoticeSettings, log: @escaping @MainActor (String) -> Void = { _ in }) -> NotificationRouter {
        let router = NotificationRouter(
            center: center, model: model, isAppActive: { true }, onOpen: {}, isEnabled: { enabled }, log: log)
        router.suggestionNotices = notices
        return router
    }

    func notices(_ clock: Clock, preferences: AppPreferences? = nil) -> SuggestionNoticeSettings {
        let notices = SuggestionNoticeSettings(preferences: preferences)
        notices.clock = { clock.now }
        return notices
    }

    func urgentMacOS(_ version: String) -> Suggestion {
        S.item(.macOSUpdate, "macOS " + version, title: "Security update: macOS " + version, urgency: .urgent, facts: version,
               action: .openSoftwareUpdate)
    }

    @Test(.timeLimit(.minutes(15))) func onlyUrgentItemsNotifyOncePerItemAndOncePerKindPerDay() async {
        let center = FakeNotificationCenter()
        let clock = Clock()
        let router = router(center, notices: notices(clock))
        await router.handle(.suggestions(items: [S.rg, S.env, S.macOS, S.disk], more: 0, mutes: []))
        #expect(center.added.map(\.identifier) == ["suggestion." + S.macOS.id, "suggestion." + S.disk.id])
        #expect(center.added.first?.content.body == "Security update: macOS Tahoe 26.2.1")
        #expect(center.added.first?.content.threadIdentifier == NotificationRouter.suggestionsThread)
        await router.handle(.suggestions(items: [S.macOS, S.disk], more: 0, mutes: []))
        #expect(center.added.count == 2, "once per item")
        clock.now = Fixtures.now.addingTimeInterval(3_600)
        await router.handle(.suggestions(items: [urgentMacOS("26.2.2")], more: 0, mutes: []))
        #expect(center.added.count == 2, "once per kind a day")
        clock.now = Fixtures.now.addingTimeInterval(25 * 3_600)
        await router.handle(.suggestions(items: [urgentMacOS("26.2.2"), S.macOS], more: 0, mutes: []))
        #expect(center.added.count == 2, "an item held back is not notified later: the feed shows it")
        await router.handle(.suggestions(items: [urgentMacOS("26.3")], more: 0, mutes: []))
        #expect(center.added.count == 3)
        await router.handle(.projects([]))
        #expect(center.added.count == 3)
    }

    @Test(.timeLimit(.minutes(15))) func notificationsCanBeTurnedOff() async {
        let center = FakeNotificationCenter()
        let clock = Clock()
        let store = defaults()
        let preferences = AppPreferences(defaults: store)
        let settings = notices(clock, preferences: preferences)
        #expect(settings.isOn, "on by default")
        settings.isOn = false
        #expect(!SuggestionNoticeSettings(preferences: preferences).isOn, "kept")
        await router(center, notices: settings).handle(.suggestions(items: [S.macOS], more: 0, mutes: []))
        #expect(center.added.isEmpty)
        settings.isOn = true
        await router(center, enabled: false, notices: settings).handle(.suggestions(items: [S.macOS], more: 0, mutes: []))
        #expect(center.added.isEmpty, "the app's own switch turns these off too")
        await NotificationRouter(center: nil, model: AppModel(), isAppActive: { true }, onOpen: {})
            .postUrgentSuggestions([S.macOS])
        await router(center, notices: settings).handle(.suggestions(items: [S.macOS], more: 0, mutes: []))
        #expect(center.added.count == 1)
        // A relaunch remembers what was notified.
        let relaunched = notices(clock, preferences: preferences)
        await router(center, notices: relaunched).handle(.suggestions(items: [S.macOS], more: 0, mutes: []))
        #expect(center.added.count == 1)
    }

    @Test(.timeLimit(.minutes(15))) func aFailedPostIsLogged() async {
        let center = FakeNotificationCenter()
        center.failAdd = true
        var logged: [String] = []
        await router(center, notices: notices(Clock()), log: { logged.append($0) })
            .handle(.suggestions(items: [S.disk], more: 0, mutes: []))
        #expect(logged == ["notifications: posting failed"])
    }

    @Test func clickingOneShowsItsRowOnHome() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.suggestions(items: [S.rg, S.macOS], more: 0, mutes: []))
        model.show(.inbox)
        var opened = 0
        let router = NotificationRouter(center: nil, model: model, isAppActive: { true }, onOpen: { opened += 1 })
        router.respond(action: UNNotificationDismissActionIdentifier, identifier: "suggestion." + S.macOS.id)
        #expect(model.selection.area == .inbox)
        #expect(opened == 0)
        router.respond(action: UNNotificationDefaultActionIdentifier, identifier: "suggestion." + S.macOS.id)
        #expect(model.selection.area == .home)
        #expect(model.suggestions.selection == S.macOS.id)
        #expect(opened == 1)
    }

    @Test func theLedgerIsBoundedAndSurvivesABadClockOrStore() throws {
        var ledger = SuggestionNoticeLedger()
        #expect(ledger.admit([S.macOS], now: Date(timeIntervalSince1970: .nan)).isEmpty)
        for batch in 0..<6 {
            let many = (0..<50).map { urgentMacOS("\(batch).\($0)") }
            _ = ledger.admit(many, now: Fixtures.now.addingTimeInterval(TimeInterval(batch)))
        }
        #expect(ledger.items.count == SuggestionNoticeLedger.maxItems)
        let keys = Set(ledger.items.keys)
        #expect((0..<50).allSatisfy { keys.contains(SuggestionNoticeLedger.key(urgentMacOS("5.\($0)"))) }, "the newest are kept")
        #expect((0..<50).filter { keys.contains(SuggestionNoticeLedger.key(urgentMacOS("0.\($0)"))) }.count == 6)
        #expect(keys.allSatisfy { $0.count == 64 }, "a key is a hash, whatever the facts")
        // A clock set back forgets dates in the future; a month later the items are forgotten.
        _ = ledger.admit([], now: Fixtures.ago(86_400))
        #expect(ledger.items.isEmpty && ledger.kinds.isEmpty)
        _ = ledger.admit([S.macOS], now: Fixtures.now)
        _ = ledger.admit([], now: Fixtures.now.addingTimeInterval(31 * 86_400))
        #expect(ledger.items.isEmpty)

        let store = defaults()
        let preferences = AppPreferences(defaults: store)
        store.set(Data("not json".utf8), forKey: AppPreferences.suggestionNoticesKey)
        #expect(preferences.suggestionNotices == SuggestionNoticeLedger())
        store.set(Data(count: AppPreferences.maxNoticesBytes + 1), forKey: AppPreferences.suggestionNoticesKey)
        #expect(preferences.suggestionNotices == SuggestionNoticeLedger())
        var stored = SuggestionNoticeLedger()
        _ = stored.admit([S.disk], now: Fixtures.now)
        preferences.suggestionNotices = stored
        #expect(preferences.suggestionNotices == stored)
    }

    @Test func theShellGivesTheRouterTheStoredSwitch() {
        let store = defaults()
        let settings = AppSettings(
            preferences: AppPreferences(defaults: store), updater: nil, applyAppearance: { _ in }, fontFamilies: { [] })
        settings.suggestions.isOn = false
        #expect(store.object(forKey: AppPreferences.suggestionNotificationsKey) as? Bool == false)
    }
}
