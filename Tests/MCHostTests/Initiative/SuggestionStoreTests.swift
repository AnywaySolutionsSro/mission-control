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
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("suggestions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = try Store(path: folder.appendingPathComponent("store.sqlite").path)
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
        try store.withDatabase { db in
            try db.execute("INSERT INTO supervisor_suggestion_mutes (kind, subject) VALUES ('cargo', '')")
        }
        #expect(try s.mutes().map(\.kind) == [.unknown])
    }

    @Test func everyMethodCreatesTheTablesItNeeds() throws {
        let fresh = try Store(path: ":memory:")
        #expect(try SuggestionStore(store: fresh).mutes().isEmpty)
        #expect(try !SuggestionStore(store: try Store(path: ":memory:")).dismiss("x"))
        #expect(try !SuggestionStore(store: try Store(path: ":memory:")).snooze("x", until: Self.t0))
        #expect(try SuggestionStore(store: try Store(path: ":memory:")).visible(now: Self.t0, projectPath: nil).items.isEmpty)
        try SuggestionStore(store: try Store(path: ":memory:")).mute(kind: .idea, subject: nil)
        try SuggestionStore(store: try Store(path: ":memory:")).unmute(kind: .idea, subject: nil)
        #expect(SuggestionStore.schema.count == 2)
    }
}
