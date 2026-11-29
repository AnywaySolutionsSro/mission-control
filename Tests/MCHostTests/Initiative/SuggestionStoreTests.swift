import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension SuggestionFact {
    func with(facts: String) -> SuggestionFact {
        SuggestionFact(kind: kind, subject: subject, projectPath: projectPath, title: title, detail: detail,
                       urgency: urgency, facts: facts, action: action)
    }
}

@Suite struct SuggestionStoreTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let t1 = t0.addingTimeInterval(86_400)
    let t2 = t0.addingTimeInterval(2 * 86_400)
    let s: SuggestionStore
    let store: Store
    let rg = Self.fact("ripgrep", facts: "14.1.0->14.1.1")

    init() throws {
        store = try Store(path: ":memory:")
        s = SuggestionStore(store: store)
    }

    static func fact(
        _ subject: String, kind: Suggestion.Kind = .brewFormula, facts: String = "1->2",
        urgency: Suggestion.Urgency = .info, projectPath: String? = nil
    ) -> SuggestionFact {
        SuggestionFact(
            kind: kind, subject: subject, projectPath: projectPath, title: "Update \(subject)", detail: facts,
            urgency: urgency, facts: facts,
            action: .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", subject]))
    }

    func ids(_ now: Date, _ project: String? = nil) throws -> [String] {
        try s.visible(now: now, projectPath: project).items.map(\.id)
    }

    @Test func aRepeatedFactIsOneItemWithItsFirstSeenDate() throws {
        try s.replace(kind: .brewFormula, with: [rg], now: Self.t0)
        try s.replace(kind: .brewFormula, with: [rg], now: t1)
        let items = try s.visible(now: t1, projectPath: nil).items
        #expect(items.map(\.firstSeen) == [Self.t0])
        #expect(items == [Suggestion(
            id: "brewFormula:ripgrep", kind: .brewFormula, subject: "ripgrep", projectPath: nil,
            title: "Update ripgrep", detail: "14.1.0->14.1.1", urgency: .info, facts: "14.1.0->14.1.1",
            action: rg.action, firstSeen: Self.t0)])
    }

    @Test func aDismissedItemStaysGoneUntilItsFactsChange() throws {
        try s.replace(kind: .brewFormula, with: [rg], now: Self.t0)
        #expect(try s.dismiss("brewFormula:ripgrep"))
        try s.replace(kind: .brewFormula, with: [rg], now: t1)
        #expect(try s.visible(now: t1, projectPath: nil).items.isEmpty)
        try s.replace(kind: .brewFormula, with: [rg.with(facts: "14.1.0->14.2.0")], now: t2)
        #expect(try ids(t2) == ["brewFormula:ripgrep"])
        // The older facts coming back after the newer ones does not bring the old dismissal back.
        try s.replace(kind: .brewFormula, with: [rg], now: t2)
        #expect(try ids(t2) == ["brewFormula:ripgrep"])
        #expect(try !s.dismiss("brewFormula:missing"))
    }

    @Test func aDismissalOutlivesAnItemThatBrieflyDisappears() throws {
        try s.replace(kind: .brewFormula, with: [rg], now: Self.t0)
        _ = try s.dismiss("brewFormula:ripgrep")
        try s.replace(kind: .brewFormula, with: [], now: t1)
        #expect(try !s.dismiss("brewFormula:ripgrep"))
        try s.replace(kind: .brewFormula, with: [rg], now: t2)
        #expect(try ids(t2).isEmpty)
    }

    @Test func aSnoozedItemReturnsWhenItsTimePasses() throws {
        try s.replace(kind: .brewFormula, with: [rg], now: Self.t0)
        #expect(try s.snooze("brewFormula:ripgrep", until: t1))
        #expect(try ids(Self.t0).isEmpty)
        #expect(try ids(t1.addingTimeInterval(-1)).isEmpty)
        #expect(try ids(t1) == ["brewFormula:ripgrep"])
        #expect(try !s.snooze("brewFormula:missing", until: t1))
        // A snoozed item that drops out and comes back is still snoozed.
        _ = try s.snooze("brewFormula:ripgrep", until: t2)
        try s.replace(kind: .brewFormula, with: [], now: t1)
        try s.replace(kind: .brewFormula, with: [rg], now: t1)
        #expect(try ids(t1).isEmpty)
        #expect(try s.visible(now: t2, projectPath: nil).items.map(\.firstSeen) == [t1])
    }

    @Test func aMuteHidesAPackageOrAWholeKindAndCanBeUndone() throws {
        let fd = Self.fact("fd")
        try s.replace(kind: .brewFormula, with: [rg, fd], now: Self.t0)
        try s.replace(kind: .npmGlobal, with: [Self.fact("pnpm", kind: .npmGlobal)], now: Self.t0)
        try s.mute(kind: .brewFormula, subject: "ripgrep")
        try s.mute(kind: .brewFormula, subject: "ripgrep")
        #expect(try ids(Self.t0) == ["brewFormula:fd", "npmGlobal:pnpm"])
        try s.mute(kind: .npmGlobal, subject: nil)
        #expect(try ids(Self.t0) == ["brewFormula:fd"])
        try s.mute(kind: .brewFormula, subject: "")
        #expect(try ids(Self.t0).isEmpty)
        let mutes = try s.mutes()
        #expect(mutes.map(\.kind) == [.brewFormula, .brewFormula, .npmGlobal])
        #expect(mutes.map(\.subject) == [nil, "ripgrep", nil])
        try s.unmute(kind: .brewFormula, subject: nil)
        try s.unmute(kind: .npmGlobal, subject: "")
        #expect(try ids(Self.t0) == ["brewFormula:fd", "npmGlobal:pnpm"])
        try s.unmute(kind: .brewFormula, subject: "ripgrep")
        #expect(try ids(Self.t0) == ["brewFormula:fd", "brewFormula:ripgrep", "npmGlobal:pnpm"])
        #expect(try s.mutes().isEmpty)
    }

    @Test func anItemNoLongerReportedDisappears() throws {
        try s.replace(kind: .brewFormula, with: [rg, Self.fact("fd")], now: Self.t0)
        try s.replace(kind: .npmGlobal, with: [Self.fact("pnpm", kind: .npmGlobal)], now: Self.t0)
        try s.replace(kind: .brewFormula, with: [Self.fact("fd")], now: t1)
        #expect(try ids(t1) == ["brewFormula:fd", "npmGlobal:pnpm"])
        try s.replace(kind: .brewFormula, with: [], now: t1)
        #expect(try ids(t1) == ["npmGlobal:pnpm"])
        // Not dismissed or snoozed: the row is gone, so it comes back new.
        try s.replace(kind: .brewFormula, with: [rg], now: t2)
        #expect(try s.visible(now: t2, projectPath: nil).items.first { $0.subject == "ripgrep" }?.firstSeen == t2)
        let rows = try store.withDatabase { db in
            try db.query("SELECT COUNT(*) FROM supervisor_suggestions") { $0.int(0) }
        }
        #expect(rows == [2])
    }

    @Test func urgentComesFirstAndFiftyAreShownWithACountOfTheRest() throws {
        let facts = (0..<60).map { Self.fact(String(format: "pkg%02d", $0)) }
            + [Self.fact("security", kind: .macOSUpdate, urgency: .urgent), Self.fact("disk", kind: .diskPressure, urgency: .soon)]
        try s.replace(kind: .brewFormula, with: Array(facts[30..<60]), now: Self.t0)
        try s.replace(kind: .npmGlobal, with: [], now: Self.t0)
        try s.replace(kind: .brewFormula, with: Array(facts[0..<60]), now: t1)
        try s.replace(kind: .macOSUpdate, with: [facts[60]], now: t2)
        try s.replace(kind: .diskPressure, with: [facts[61]], now: t2)
        let v = try s.visible(now: t2, projectPath: nil)
        #expect(v.items.count == 50)
        #expect(v.more == 12)
        #expect(v.items.first?.urgency == .urgent)
        #expect(v.items.map(\.subject).prefix(4) == ["security", "disk", "pkg30", "pkg31"])
        #expect(v.items[32].subject == "pkg00")
        #expect(SuggestionStore.maxShown == 50)
    }

    @Test func aProjectFeedHoldsOnlyThatProjectsItems() throws {
        try s.replace(kind: .idea, with: [Self.fact("a", kind: .idea, projectPath: "/p"),
                                          Self.fact("b", kind: .idea, projectPath: "/q")], now: Self.t0)
        try s.replace(kind: .brewFormula, with: [rg], now: Self.t0)
        #expect(try ids(Self.t0, "/p") == ["idea:a"])
        #expect(try ids(Self.t0, "/r").isEmpty)
        #expect(try ids(Self.t0).count == 3)
        #expect(try s.visible(now: Self.t0, projectPath: "/q").more == 0)
    }

    @Test func storedValuesANewerHostWroteReadAsUnknownAndNone() throws {
        try s.replace(kind: .brewFormula, with: [rg], now: Self.t0)
        try store.withDatabase { db in
            try db.execute("UPDATE supervisor_suggestions SET kind = 'cargo', urgency = 'dire', action = '{'")
        }
        let item = try #require(try s.visible(now: Self.t0, projectPath: nil).items.first)
        #expect(item.kind == .unknown)
        #expect(item.urgency == .info)
        #expect(item.action == .none)
    }

    @Test func aNewerHostsMuteIsListedAndCanBeRemoved() throws {
        try store.withDatabase { db in
            try db.execute("INSERT INTO supervisor_suggestion_mutes (kind, subject) VALUES ('cargo', '')")
        }
        #expect(try s.mutes().map(\.kind) == [.unknown])
        #expect(try s.rawMutes().map(\.kind) == ["cargo"])
        try s.unmute(rawKind: "cargo", subject: nil)
        #expect(try s.rawMutes().isEmpty)
    }

    @Test func aFreshStoreHasTheTablesFromItsMigration() throws {
        let fresh = SuggestionStore(store: try Store(path: ":memory:"))
        #expect(try fresh.mutes().isEmpty)
        #expect(try !fresh.dismiss("x"))
        #expect(try fresh.visible(now: Self.t0, projectPath: nil).items.isEmpty)
        #expect(Migrations.all.last == SuggestionStore.schema)
    }

    @Test func aDismissalEndsSevenDaysAfterItsItemStopsBeingReported() throws {
        let week = SuggestionStore.unreportedRetention
        #expect(week == 7 * 86_400)
        try s.replace(kind: .brewFormula, with: [rg, Self.fact("fd")], now: Self.t0)
        _ = try s.dismiss("brewFormula:ripgrep")
        _ = try s.dismiss("brewFormula:fd")
        try s.replace(kind: .brewFormula, with: [], now: t1)
        let since = try store.withDatabase { db in
            try db.query("SELECT unreported_since FROM supervisor_suggestions ORDER BY id") { $0.optionalReal(0) }
        }
        #expect(since == [t1.timeIntervalSince1970, t1.timeIntervalSince1970])
        // Back within the week: still dismissed, and no longer unreported.
        let soon = t1.addingTimeInterval(week - 1)
        try s.replace(kind: .brewFormula, with: [rg], now: soon)
        #expect(try ids(soon).isEmpty)
        #expect(try store.withDatabase { db in
            try db.query("SELECT unreported_since FROM supervisor_suggestions WHERE id = 'brewFormula:ripgrep'") {
                $0.optionalReal(0)
            }
        } == [nil])
        // Back after the week: shown again, as new.
        let late = t1.addingTimeInterval(week)
        try s.replace(kind: .brewFormula, with: [rg, Self.fact("fd")], now: late)
        let items = try s.visible(now: late, projectPath: nil).items
        #expect(items.map(\.id) == ["brewFormula:fd"])
        #expect(items.first?.firstSeen == late)
    }

    @Test func aSnoozeEndsWhenTheUrgencyRises() throws {
        let disk = Self.fact("/", kind: .diskPressure, facts: "low", urgency: .soon)
        try s.replace(kind: .diskPressure, with: [disk], now: Self.t0)
        _ = try s.snooze("diskPressure:/", until: t2)
        try s.replace(kind: .diskPressure, with: [Self.fact("/", kind: .diskPressure, facts: "low", urgency: .info)], now: t1)
        #expect(try ids(t1).isEmpty)
        // The same urgency, or a lower one, keeps the snooze.
        try s.replace(kind: .diskPressure, with: [Self.fact("/", kind: .diskPressure, facts: "low", urgency: .info)], now: t1)
        #expect(try ids(t1).isEmpty)
        try s.replace(kind: .diskPressure, with: [Self.fact("/", kind: .diskPressure, facts: "low", urgency: .urgent)], now: t1)
        #expect(try s.visible(now: t1, projectPath: nil).items.map(\.urgency) == [.urgent])
        #expect(SuggestionStore.urgencyRank("u") == "CASE u WHEN 'info' THEN 0 WHEN 'soon' THEN 1 WHEN 'urgent' THEN 2 ELSE 0 END")
    }

    @Test func otherKindsRepeatedIdsLongSubjectsAndExtrasAreDropped() throws {
        let first = Self.fact("ripgrep", facts: "first")
        let long = Self.fact(String(repeating: "a", count: SuggestionStore.maxSubjectBytes + 1))
        let edge = Self.fact(String(repeating: "b", count: SuggestionStore.maxSubjectBytes))
        try s.replace(kind: .brewFormula, with: [first, Self.fact("pnpm", kind: .npmGlobal), rg, long, edge], now: Self.t0)
        let items = try s.visible(now: Self.t0, projectPath: nil).items
        #expect(items.map(\.subject) == [edge.subject, "ripgrep"])
        #expect(items.last?.facts == "first")
        let many = (0..<(SuggestionStore.maxPerKind + 5)).map { Self.fact("p\($0)") }
        try s.replace(kind: .brewFormula, with: many, now: t1)
        let v = try s.visible(now: t1, projectPath: nil)
        #expect(v.items.count + v.more == SuggestionStore.maxPerKind)
    }

    @Test func longTextsAreCut() throws {
        let big = SuggestionFact(
            kind: .environment, subject: "hook", projectPath: "/p", title: String(repeating: "t", count: 5000),
            detail: String(repeating: "d", count: 5000), urgency: .soon, facts: String(repeating: "f", count: 5000),
            action: .openDoctor(prompt: "fix it"))
        try s.replace(kind: .environment, with: [big], now: Self.t0)
        let item = try #require(try s.visible(now: Self.t0, projectPath: "/p").items.first)
        #expect(item.title.utf8.count <= SuggestionStore.maxTitleBytes)
        #expect(item.detail.utf8.count <= SuggestionStore.maxDetailBytes)
        #expect(item.facts.utf8.count <= SuggestionStore.maxFactsBytes)
        #expect(item.title.hasSuffix("…"))
        #expect(item.action == .openDoctor(prompt: "fix it"))
    }
}
