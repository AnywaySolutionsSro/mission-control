import Foundation
import MCHost
import MCProtocol
import Testing
@testable import MCUI

/// Sessions and decisions shaped for the "Needs you" queue.
enum AttentionFixtures {
    static func session(
        _ id: String, _ status: SessionStatus, age: TimeInterval, task: String? = nil, needsTerminal: Bool? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: id, name: "proj-\(id)", projectPath: "/Users/me/code/proj", status: status,
            lastActivity: Fixtures.ago(age), task: task, needsTerminal: needsTerminal
        )
    }

    /// One of each kind the host can signal today, plus one approval.
    static let mixed: [SessionInfo] = [
        Fixtures.session("s-7f3a", project: "atelier", status: .waitingOnMe, age: 720, task: "Ship the gallery grid"),
        Fixtures.session("s-q1", project: "billing-api", status: .waitingOnMe, age: 90, task: "Which currency?"),
        Fixtures.session("s-e5d2", project: "search-svc", status: .errored, age: 180, task: "Fix flaky ranking test"),
        SessionInfo(
            id: "s-t9", name: "docs-site-t9", projectPath: "/Users/me/code/docs-site", status: .working,
            lastActivity: Fixtures.ago(40), task: "Trust this folder?", needsTerminal: true
        ),
        Fixtures.session("s-f4", project: "mission-control", status: .idle, age: 30, task: "Trim the sessions table"),
        Fixtures.session("s-d5", project: "atelier", status: .done, age: 4_000, task: nil),
        Fixtures.session("s-w6", project: "billing-api", status: .working, age: 1_500, task: "Upgrade to Rust 1.92", agent: .codex),
        Fixtures.session("s-w7", project: "docs-site", status: .working, age: 30, task: "Busy and fine"),
    ]

    static let approvals = [Fixtures.decisions[0]]

    @MainActor
    static func model(
        sessions: [SessionInfo] = mixed, pending: [DecisionRecord] = approvals, now: Date = Fixtures.now
    ) -> AppModel {
        let model = AppModel(now: now, clock: { now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: pending)))
        return model
    }
}

/// An in-memory marks store that counts saves.
final class MemoryMarks: AttentionMarksStoring, @unchecked Sendable {
    var stored: AttentionMarks
    var saves = 0

    init(_ marks: AttentionMarks = AttentionMarks()) {
        stored = marks
    }

    func load() -> AttentionMarks { stored }

    func save(_ marks: AttentionMarks) {
        stored = marks
        saves += 1
    }
}

@MainActor
struct AttentionDerivationTests {
    let stuck: TimeInterval = 600

    func kind(_ session: SessionInfo, signals: AttentionSignals = AttentionSignals()) -> AttentionKind? {
        AttentionDerivation.kind(of: session, now: Fixtures.now, stuckAfter: stuck, signals: signals)
    }

    /// Each signal → its kind; the first matching rule wins.
    @Test func derivationTable() {
        typealias F = AttentionFixtures
        #expect(kind(F.session("a", .waitingOnMe, age: 5)) == .question)
        #expect(kind(F.session("a", .errored, age: 5)) == .errored)
        #expect(kind(F.session("a", .idle, age: 5)) == .finished)
        #expect(kind(F.session("a", .done, age: 5)) == .finished)
        #expect(kind(F.session("a", .working, age: 599)) == nil)
        #expect(kind(F.session("a", .working, age: 600)) == .stuck)
        #expect(kind(F.session("a", .unknown, age: 5_000)) == nil)
        #expect(kind(F.session("a", .working, age: 5, needsTerminal: true)) == .needsTerminal)
        #expect(kind(F.session("a", .errored, age: 5, needsTerminal: true)) == .needsTerminal)
        #expect(kind(F.session("a", .working, age: 5, needsTerminal: false)) == nil)
        let limit = AttentionSignals(limitReached: { $0.id == "a" })
        #expect(kind(F.session("a", .errored, age: 5, needsTerminal: true), signals: limit) == .limitReached)
        let login = AttentionSignals(loginRequired: { _ in true }, limitReached: { _ in true })
        #expect(kind(F.session("a", .errored, age: 5), signals: login) == .loginRequired)
    }

    /// An interrupted session is the recovery banner's, not the queue's.
    @Test func interruptedSessionsAreNotInTheQueue() {
        #expect(kind(AttentionFixtures.session("a", .interrupted, age: 5_000)) == nil)
    }

    // MARK: Host signals

    func usage(fiveHour: Double? = nil, sevenDay: Double? = nil, resetsIn: TimeInterval? = 3_600) -> SubscriptionUsage {
        let resets = resetsIn.map { Fixtures.now.addingTimeInterval($0) }
        return SubscriptionUsage(
            fiveHourPercent: fiveHour, fiveHourResetsAt: resets, sevenDayPercent: sevenDay, sevenDayResetsAt: resets,
            observedAt: Fixtures.now)
    }

    @Test func aWindowAt95PercentThatHasNotResetIsTheLimit() {
        #expect(!AppModel.isAtLimit(nil, now: Fixtures.now))
        #expect(!AppModel.isAtLimit(usage(), now: Fixtures.now))
        #expect(!AppModel.isAtLimit(usage(fiveHour: 94.9, sevenDay: 50), now: Fixtures.now))
        #expect(AppModel.isAtLimit(usage(fiveHour: 95), now: Fixtures.now))
        #expect(AppModel.isAtLimit(usage(fiveHour: 10, sevenDay: 100), now: Fixtures.now))
        // A window with no reset time counts; one whose reset has passed does not.
        #expect(AppModel.isAtLimit(usage(fiveHour: 99, resetsIn: nil), now: Fixtures.now))
        #expect(!AppModel.isAtLimit(usage(fiveHour: 99, resetsIn: -1), now: Fixtures.now))
    }

    @Test func aClaudeSessionStoppedAtTheLimitReadsAsLimitReached() {
        let sessions = [
            AttentionFixtures.session("stopped", .errored, age: 60),
            AttentionFixtures.session("fine", .idle, age: 60),
            Fixtures.session("codex", project: "proj", status: .errored, age: 60, task: nil, agent: .codex),
        ]
        let model = AttentionFixtures.model(sessions: sessions, pending: [])
        #expect(model.attention.others.first { $0.sessionId == "stopped" }?.kind == .errored)

        model.apply(.event(seq: 2, .usage(usage(fiveHour: 97))))
        #expect(model.attention.others.first { $0.sessionId == "stopped" }?.kind == .limitReached)
        // Only a stopped Claude session: the limit is the Claude subscription's.
        #expect(model.attention.others.first { $0.sessionId == "fine" }?.kind == .finished)
        #expect(model.attention.others.first { $0.sessionId == "codex" }?.kind == .errored)

        model.apply(.event(seq: 3, .usage(usage(fiveHour: 12))))
        #expect(model.attention.others.first { $0.sessionId == "stopped" }?.kind == .errored)
    }

    @Test func aSessionWhoseSignInEndedReadsAsLoginRequired() {
        let model = AttentionFixtures.model(sessions: [AttentionFixtures.session("a", .errored, age: 60)], pending: [])
        func state(needsLogin: Bool) -> SessionLifecycleState {
            SessionLifecycleState(sessionId: "a", needsLogin: needsLogin, model: nil, effort: nil, restartAvailable: false, busy: false)
        }
        model.apply(.sessionLifecycle(state(needsLogin: true)))
        #expect(model.sessionsNeedingLogin == ["a"])
        #expect(model.attention.others.map(\.kind) == [.loginRequired])
        // Signing in wins over the limit, as in the derivation table.
        model.apply(.event(seq: 2, .usage(usage(sevenDay: 99))))
        #expect(model.attention.others.map(\.kind) == [.loginRequired])

        model.apply(.sessionLifecycle(state(needsLogin: false)))
        #expect(model.sessionsNeedingLogin.isEmpty)
        #expect(model.attention.others.map(\.kind) == [.limitReached])
    }

    @Test func theDefaultSignalsSayNo() {
        let session = AttentionFixtures.session("a", .working, age: 1)
        #expect(!AttentionSignals().loginRequired(session))
        #expect(!AttentionSignals().limitReached(session))
    }

    @Test func mixedQueueIsInPriorityOrderWithApprovalsFirst() {
        let model = AttentionFixtures.model()
        let items = model.attention.items
        #expect(items.map(\.kind) == [.approval, .question, .errored, .needsTerminal, .finished, .finished, .stuck])
        #expect(items.map(\.sessionId) == ["s-7f3a", "s-q1", "s-e5d2", "s-t9", "s-d5", "s-f4", "s-w6"])
        // A session with a pending decision is the approval, not also a question.
        #expect(items.filter { $0.sessionId == "s-7f3a" }.count == 1)
        #expect(items[0].decisionId == Fixtures.id(1))
        #expect(items[0].id == "approval:" + Fixtures.id(1).uuidString)
        #expect(items[0].reason == "Push to main")
        #expect(items[0].action == .decide)
        #expect(!items[0].isDismissible)
    }

    @Test func itemsCarrySanitizedTextAndAStableId() throws {
        let hostile = SessionInfo(
            id: "s-x", name: "\u{1B}[31mevil\u{202E}", projectPath: "/Users/me/code/\u{1B}]0;t\u{07}p", status: .idle,
            lastActivity: Fixtures.ago(10), task: "**bold** [link](https://evil.example)\u{1B}[0m" + String(repeating: "z", count: 900)
        )
        let model = AttentionFixtures.model(sessions: [hostile], pending: [])
        let item = try #require(model.attention.items.first)
        #expect(item.id == "finished:s-x:\(Int64(Fixtures.ago(10).timeIntervalSince1970 * 1000))")
        #expect(!item.sessionName.contains("\u{1B}"))
        #expect(!item.projectName.contains("\u{07}"))
        #expect(!item.reason.contains("\u{1B}"))
        #expect(item.reason.hasPrefix("Finished its turn · "))
        #expect(item.reason.count <= AppModel.Limits.summary)
        #expect(item.action == .openSession)
        #expect(item.since == Fixtures.ago(10))
        #expect(item.raisedAt == item.since)
    }

    @Test func reasonsAndActionsPerKind() {
        let session = AttentionFixtures.session("a", .working, age: 1)
        let lines = AttentionKind.allCases.map { AttentionDerivation.reason($0, session: session, stuckAfter: 900) }
        #expect(lines.allSatisfy { !$0.isEmpty })
        #expect(AttentionDerivation.reason(.stuck, session: session, stuckAfter: 900) == "No update for over 15 min")
        #expect(AttentionDerivation.reason(.stuck, session: session, stuckAfter: 10) == "No update for over 1 min")
        #expect(AttentionDerivation.reason(.approval, session: session, stuckAfter: 1) == "Waiting for your answer")
        #expect(AttentionAction(.needsTerminal) == .openTerminal)
        #expect(AttentionAction(.loginRequired) == .logIn)
        #expect(AttentionAction(.stuck) == .openSession)
        let actions: [AttentionAction] = [.decide, .openSession, .openTerminal, .logIn]
        #expect(Set(actions.map(\.title)).count == 4)
        #expect(Set(actions.map(\.symbol)).count == 4)
    }

    @Test func stuckIsRaisedWhenTheQuietTimeRunsOut() throws {
        let model = AttentionFixtures.model(sessions: [AttentionFixtures.session("w", .working, age: 700)], pending: [])
        let item = try #require(model.attention.items.first)
        #expect(item.kind == .stuck)
        #expect(item.raisedAt == Fixtures.ago(100))
        #expect(item.reason == "No update for over 10 min")
    }

    @Test func orderBreaksTiesById() {
        let model = AttentionFixtures.model(
            sessions: [AttentionFixtures.session("b", .idle, age: 5), AttentionFixtures.session("a", .idle, age: 5)],
            pending: []
        )
        #expect(model.attention.items.map(\.sessionId) == ["a", "b"])
    }
}

@MainActor
struct AttentionQueueTests {
    @Test func filtersSplitApprovalsFromTheRest() {
        let model = AttentionFixtures.model()
        let queue = model.attention
        #expect(queue.filter == .all)
        #expect(queue.approvalCount == 1)
        #expect(queue.otherCount == 6)
        #expect(queue.count(for: .all) == 7)
        #expect(queue.count(for: .approvals) == 1)
        #expect(queue.count(for: .other) == 6)
        #expect(queue.others.count == 6)
        #expect(queue.showsApprovals)
        queue.filter = .approvals
        #expect(queue.others.isEmpty)
        #expect(queue.showsApprovals)
        queue.filter = .other
        #expect(queue.others.count == 6)
        #expect(!queue.showsApprovals)
        #expect(AttentionFilter.allCases.map(\.title) == ["All", "Approvals", "Other"])
        #expect(AttentionFilter.other.id == "other")
    }

    @Test func theSearchNarrowsTheOtherItems() {
        let model = AttentionFixtures.model()
        model.query = "search-svc"
        #expect(model.attention.others.map(\.sessionId) == ["s-e5d2"])
        model.query = "seems stuck"
        #expect(model.attention.others.map(\.kind) == [.stuck])
        model.query = ""
        #expect(model.attention.others.count == 6)
    }

    @Test func theBadgeCountsApprovalsAndUnseenItems() {
        let model = AttentionFixtures.model()
        #expect(model.attention.unseenCount == 7)
        let finished = model.attention.items.first { $0.kind == .finished }!
        model.attention.markSeen(finished.id)
        #expect(model.attention.unseenCount == 6)
        #expect(model.attention.item(id: finished.id)?.isSeen == true)
        // Seen twice, or an approval, or an unknown id: nothing changes.
        model.attention.markSeen(finished.id)
        model.attention.markSeen(model.attention.items[0].id)
        model.attention.markSeen("nope")
        #expect(model.attention.unseenCount == 6)
    }

    @Test func dismissingRemovesAnItemUntilItHappensAgain() {
        let model = AttentionFixtures.model()
        let errored = model.attention.items.first { $0.kind == .errored }!
        model.attention.dismiss(errored.id)
        #expect(model.attention.item(id: errored.id) == nil)
        #expect(model.attention.otherCount == 5)
        // Approvals cannot be dismissed.
        model.attention.dismiss(model.attention.items[0].id)
        model.attention.dismiss("nope")
        #expect(model.attention.approvalCount == 1)
        // The same failure again later is a new item.
        let again = AttentionFixtures.session("s-e5d2", .errored, age: 1)
        model.apply(.event(seq: 2, .sessionUpdated(again)))
        #expect(model.attention.items.contains { $0.sessionId == "s-e5d2" && $0.kind == .errored })
    }

    @Test func marksPersistAcrossLaunches() {
        let store = MemoryMarks()
        let first = AttentionModelTests.model(store: store)
        let finished = first.attention.items.first { $0.kind == .finished }!
        let errored = first.attention.items.first { $0.kind == .errored }!
        first.attention.markSeen(finished.id)
        first.attention.dismiss(errored.id)
        #expect(store.saves == 2)
        let second = AttentionModelTests.model(store: store)
        #expect(second.attention.item(id: finished.id)?.isSeen == true)
        #expect(second.attention.item(id: errored.id) == nil)
        #expect(second.attention.unseenCount == 5)
    }

    @Test func theSessionOnScreenNeedsNoTelling() {
        let store = MemoryMarks()
        let model = AttentionModelTests.model(store: store)
        model.show(.sessions)
        model.select(session: "s-f4")
        model.tick()
        let item = model.attention.items.first { $0.sessionId == "s-f4" }!
        #expect(item.isSeen)
        #expect(store.stored.isSeen(item.id))
        let saves = store.saves
        model.tick()
        #expect(store.saves == saves)
        // Approvals stay unseen while on screen.
        model.select(session: "s-7f3a")
        model.tick()
        #expect(!model.attention.items[0].isSeen)
    }

    @Test func changesReportFreshArrivalsAndDepartures() {
        let model = AttentionFixtures.model(sessions: [AttentionFixtures.session("a", .working, age: 1)], pending: [])
        var arrived: [[String]] = []
        var departed: [[String]] = []
        model.attention.onChange = { new, gone in
            arrived.append(new.map(\.id))
            departed.append(gone)
        }
        // A fresh finished turn arrives.
        model.apply(.event(seq: 2, .sessionUpdated(AttentionFixtures.session("a", .idle, age: 0))))
        #expect(arrived.last?.first?.hasPrefix("finished:a:") == true)
        // Back to work: it departs.
        let finishedId = arrived.last!.first!
        model.apply(.event(seq: 3, .sessionUpdated(AttentionFixtures.session("a", .working, age: 0))))
        #expect(departed.last == [finishedId])
        #expect(arrived.last == [])
        // A stale one (from before a reconnect) is listed but not announced.
        let count = arrived.count
        model.apply(.event(seq: 4, .sessionUpdated(AttentionFixtures.session("b", .errored, age: 3_600))))
        #expect(arrived.count == count)
        #expect(model.attention.items.contains { $0.sessionId == "b" })
    }

    @Test func nothingAlreadyThereAtLaunchIsAnnounced() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        var arrivals: [[AttentionItem]] = []
        model.attention.onChange = { new, _ in arrivals.append(new) }
        model.tick()
        model.apply(.event(seq: 1, .snapshot(sessions: [], pending: [])))
        // The first sessions seen are what was already there: listed, not announced.
        model.apply(.event(seq: 2, .snapshot(sessions: [AttentionFixtures.session("a", .idle, age: 0)], pending: [])))
        #expect(arrivals.isEmpty)
        #expect(model.attention.items.count == 1)
        model.apply(.event(seq: 3, .sessionUpdated(AttentionFixtures.session("b", .errored, age: 0))))
        #expect(arrivals.map { $0.map(\.sessionId) } == [["b"]])
    }

    @Test func aTickTurnsAQuietWorkingSessionStuck() {
        final class Clock: @unchecked Sendable { var now = Fixtures.now }
        let clock = Clock()
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.attention.stuckAfter = { 60 }
        model.apply(.event(seq: 1, .snapshot(sessions: [AttentionFixtures.session("a", .working, age: 0)], pending: [])))
        #expect(model.attention.items.isEmpty)
        clock.now = Fixtures.now.addingTimeInterval(61)
        model.tick()
        #expect(model.attention.items.map(\.kind) == [.stuck])
    }
}

@MainActor
struct AttentionModelTests {
    static func model(store: MemoryMarks) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.attention.use(store: store)
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: AttentionFixtures.mixed, pending: AttentionFixtures.approvals)))
        return model
    }

    @Test func openingAnApprovalSelectsItsCardInTheInbox() {
        let model = AttentionFixtures.model()
        model.show(.sessions)
        model.openAttention(model.attention.items[0])
        #expect(model.selection.area == .inbox)
        #expect(model.selection.decisionId == Fixtures.id(1))
    }

    @Test func openingAnyOtherItemShowsItsSessionAndMarksItSeen() {
        let model = AttentionFixtures.model()
        let terminal = model.attention.items.first { $0.kind == .needsTerminal }!
        model.openAttention(id: terminal.id)
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == "s-t9")
        #expect(model.attention.item(id: terminal.id)?.isSeen == true)
    }

    @Test func anItemWhoseSessionLeftOrAnUnknownIdOpensNothing() {
        let model = AttentionFixtures.model()
        let finished = model.attention.items.first { $0.sessionId == "s-f4" }!
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-f4")))
        model.openAttention(finished)
        #expect(model.selection.area == .inbox)
        model.show(.decided)
        model.openAttention(id: "finished:gone:1")
        #expect(model.selection.area == .inbox)
    }

    /// The approvals path is unchanged, except that the decision keys never act on a card
    /// the "Other" filter hides.
    @Test func decisionKeysIgnoreHiddenApprovals() {
        let sent = SentMessages()
        let model = AttentionFixtures.model()
        model.onSend = { sent.record($0) }
        model.attention.filter = .other
        model.approveSelected()
        model.denySelected(message: nil)
        #expect(sent.all.isEmpty)
        model.attention.filter = .all
        model.approveSelected()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil)])
    }
}

@MainActor
struct AttentionMarksTests {
    @Test func marksAreCappedAndValidated() {
        var marks = AttentionMarks()
        for n in 0..<(AttentionMarks.limit + 5) {
            marks = marks.markingSeen("id-\(n)")
        }
        #expect(marks.seen.count == AttentionMarks.limit)
        #expect(marks.seen.first == "id-5")
        #expect(!marks.isSeen("id-0"))
        marks = marks.markingSeen("id-5")
        #expect(marks.seen.last == "id-5")
        #expect(marks.seen.count == AttentionMarks.limit)
        let cleaned = AttentionMarks(seen: ["", String(repeating: "x", count: 300), "ok"], dismissed: ["d"])
        #expect(cleaned.seen == ["ok"])
        #expect(cleaned.isDismissed("d"))
        #expect(cleaned.isSeen("d"))
        #expect(!cleaned.isDismissed("ok"))
    }

    @Test func userDefaultsRoundTripAndRejectGarbage() throws {
        let scratch = ScratchDefaults()
        let store = UserDefaultsAttentionMarks(defaults: scratch.defaults)
        #expect(store.load() == AttentionMarks())
        let marks = AttentionMarks().markingSeen("a").markingDismissed("b")
        store.save(marks)
        #expect(store.load() == marks)
        scratch.defaults.set(Data("not json".utf8), forKey: UserDefaultsAttentionMarks.key)
        #expect(store.load() == AttentionMarks())
        scratch.defaults.set(Data(count: UserDefaultsAttentionMarks.maxBytes + 1), forKey: UserDefaultsAttentionMarks.key)
        #expect(store.load() == AttentionMarks())
        scratch.defaults.set(Data(#"{"dismissed":["d"]}"#.utf8), forKey: UserDefaultsAttentionMarks.key)
        #expect(store.load() == AttentionMarks(dismissed: ["d"]))
        scratch.defaults.set(Data(#"{"seen":["x"]}"#.utf8), forKey: UserDefaultsAttentionMarks.key)
        #expect(store.load() == AttentionMarks(seen: ["x"]))
        #expect(AppPreferences(defaults: scratch.defaults).attentionMarks.load() == AttentionMarks(seen: ["x"]))
    }
}

@MainActor
struct AttentionSettingsTests {
    @Test func defaultsNotifyEveryKindAndStuckIsTenMinutes() {
        let scratch = ScratchDefaults()
        let preferences = AppPreferences(defaults: scratch.defaults)
        #expect(preferences.notifyKinds == Set(AttentionKind.allCases))
        #expect(preferences.stuckMinutes == 10)
        let settings = AttentionSettings(preferences: preferences)
        #expect(AttentionKind.allCases.allSatisfy { settings.notifies($0) })
        #expect(settings.stuckInterval == 600)
    }

    @Test func togglesAndThresholdAreSavedAndClamped() {
        let scratch = ScratchDefaults()
        let preferences = AppPreferences(defaults: scratch.defaults)
        let settings = AttentionSettings(preferences: preferences)
        settings.setNotifies(.finished, false)
        settings.setNotifies(.stuck, false)
        settings.setNotifies(.stuck, true)
        #expect(!settings.notifies(.finished))
        #expect(preferences.notifyKinds == Set(AttentionKind.allCases).subtracting([.finished]))
        settings.setStuckMinutes(25)
        #expect(preferences.stuckMinutes == 25)
        settings.setStuckMinutes(0)
        #expect(settings.stuckMinutes == 1)
        settings.setStuckMinutes(10_000)
        #expect(settings.stuckMinutes == 240)
        let reloaded = AttentionSettings(preferences: AppPreferences(defaults: scratch.defaults))
        #expect(!reloaded.notifies(.finished))
        #expect(reloaded.stuckMinutes == 240)
    }

    @Test func storedGarbageReadsAsTheDefaults() {
        let scratch = ScratchDefaults()
        scratch.defaults.set(999, forKey: AppPreferences.stuckMinutesKey)
        scratch.defaults.set(["finished", "bogus"], forKey: AppPreferences.notifyKindsKey)
        let preferences = AppPreferences(defaults: scratch.defaults)
        #expect(preferences.stuckMinutes == 10)
        #expect(preferences.notifyKinds == [.finished])
        scratch.defaults.set("x", forKey: AppPreferences.stuckMinutesKey)
        #expect(preferences.stuckMinutes == 10)
    }

    @Test func hostDraftCarriesThePhoneKinds() throws {
        let config = HostConfig(projectRoots: ["~/code"], ntfy: NtfyConfig(topic: "mc-abc"), claudePath: "/c", tmuxPath: "/t")
        let draft = HostSettingsDraft(ntfyEnabled: true, ntfyServer: "https://ntfy.sh", ntfyTopic: "mc-x", projectRoots: [])
        #expect(draft.ntfyKinds == [.approval, .question, .errored, .loginRequired])
        var edited = HostSettingsDraft(config)
        edited.ntfyKinds.insert(.finished)
        #expect(edited.ntfy.pushes(.finished))
        #expect(edited.applied(to: config).ntfy.kinds?.contains("finished") == true)
        #expect(HostSettingsDraft(edited.applied(to: config)).ntfyKinds.contains(.finished))
    }
}
