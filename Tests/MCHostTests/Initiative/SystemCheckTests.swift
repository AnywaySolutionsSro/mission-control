import Foundation
import MCProtocol
import Testing
@testable import MCHost

private extension Int {
    /// Decimal gigabytes, as Finder and housekeeping count them.
    var gb: Int64 { Int64(self) * 1_000_000_000 }
}

/// The macOS update, disk pressure and clean-up checks (spec §17.1). They are pure: the
/// service runs `softwareupdate` through a runner and hands the output here.
@Suite struct SystemCheckTests {
    static func fixture(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../Fixtures/initiative/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func entry(label: String, title: String, version: String, rest: String = "Recommended: YES,") -> String {
        "* Label: \(label)\n\tTitle: \(title), Version: \(version), Size: 1000KiB, \(rest)\n"
    }

    // MARK: macOS updates

    @Test func theCheckIsTheReadOnlyListOfTheSystemTool() {
        #expect(MacOSUpdateCheck.executable == "/usr/sbin/softwareupdate")
        #expect(MacOSUpdateCheck.arguments == ["--list"])
        #expect(MacOSUpdateCheck.timeout == 180)
        #expect(MacOSUpdateCheck.interval == 86_400)
        #expect(!MacOSUpdateCheck.arguments.contains { ["--install", "-i", "--download", "-d", "sudo"].contains($0) })
    }

    @Test func eachListedUpdateIsOneSuggestionThatOpensSoftwareUpdate() throws {
        let facts = MacOSUpdateCheck.parse(try Self.fixture("softwareupdate-list.txt"))
        #expect(facts.map(\.title) == ["macOS Sequoia 15.7.2 is available", "Safari 18.6 is available"])
        #expect(facts.allSatisfy { $0.action == .openSoftwareUpdate })
        #expect(facts.first == SuggestionFact(
            kind: .macOSUpdate, subject: "macOS Sequoia 15.7.2-24G325", projectPath: nil,
            title: "macOS Sequoia 15.7.2 is available",
            detail: "Install it in System Settings → Software Update on the Studio. The Studio restarts.",
            urgency: .soon, facts: "15.7.2", action: .openSoftwareUpdate))
        #expect(facts.last?.detail == "Install it in System Settings → Software Update on the Studio.")
        #expect(facts.last?.subject == "Safari18.6SequoiaAuto-18.6")
    }

    @Test func aSecurityOrRapidResponseUpdateIsUrgent() {
        let security = Self.entry(label: "Security Update 2026-004 Sonoma-1", title: "Security Update 2026-004 Sonoma",
                                  version: "1")
        let rapid = Self.entry(label: "macOS Security Response 26.1 (a)-25B78a", title: "macOS Tahoe 26.1 (a)",
                               version: "26.1 (a)")
        let rapidTitle = Self.entry(label: "RSR-26.2", title: "Rapid Response 26.2 (b)", version: "26.2 (b)")
        #expect(MacOSUpdateCheck.parse(security).first?.urgency == .urgent)
        #expect(MacOSUpdateCheck.parse(rapid).first?.urgency == .urgent)
        #expect(MacOSUpdateCheck.parse(rapid).first?.title == "macOS Tahoe 26.1 (a) is available")
        #expect(MacOSUpdateCheck.parse(rapidTitle).first?.urgency == .urgent)
    }

    @Test func anUpdateThatIsNotRecommendedIsOnlyInformation() {
        let optional = Self.entry(label: "Tools-16", title: "Command Line Tools", version: "16.4", rest: "Recommended: NO,")
        #expect(MacOSUpdateCheck.parse(optional).first?.urgency == .info)
        #expect(MacOSUpdateCheck.parse(optional).first?.title == "Command Line Tools 16.4 is available")
        let digitInTitle = Self.entry(label: "Tools-1", title: "Tools 16 Extra", version: "1")
        #expect(MacOSUpdateCheck.parse(digitInTitle).first?.title == "Tools 16 Extra 1 is available")
        let versionInside = Self.entry(label: "Xcode-16.4", title: "Xcode 16.4 Tools", version: "16.4")
        #expect(MacOSUpdateCheck.parse(versionInside).first?.title == "Xcode 16.4 Tools is available")
    }

    @Test func noNewSoftwareMeansNoFacts() {
        #expect(MacOSUpdateCheck.parse("No new software available.\n").isEmpty)
        #expect(MacOSUpdateCheck.parse("").isEmpty)
    }

    @Test func labelsAreCleanedAndBoundedAndStrangeLinesIgnored() {
        let long = String(repeating: "a", count: 129)
        let output = [
            "garbage line", "Title: orphan, Version: 1.0,",            // a title with no label
            "* Label:   Spaced    Label  ", "\t  Title:  Spaced   Title , Version: 2.0 , Size: 1KiB,",
            "* Label: \(long)", "\tTitle: Long, Version: 1,",               // a label over 128 characters
            "* Label: Bad; rm -rf ~", "\tTitle: Bad, Version: 1,",          // characters outside the pattern
            "* Label: -option", "\tTitle: Option, Version: 1,",             // a label read as an option
            "* Label: NoVersion", "\tTitle: No version here",                // no version field
            "* Label: BadVersion", "\tTitle: Bad version, Version: 1 && x,",
            "* Label: Ctrl", "\tTitle: Ctrl\u{7}Title, Version: 1,",
            "* Label: Empty", "\tTitle: , Version: 1,",
            "* Label: Spaced Label", "\tTitle: Again, Version: 3,",          // a repeated label: first kept
            "* Label: Dangling",                                               // a label with no title
        ].joined(separator: "\n")
        let facts = MacOSUpdateCheck.parse(output)
        #expect(MacOSUpdateCheck.parseCounting(output).dropped == 9)
        #expect(MacOSUpdateCheck.parseCounting(output).facts == facts)
        #expect(facts.map(\.subject) == ["Spaced Label"])
        #expect(facts.first?.title == "Spaced Title 2.0 is available")
        #expect(facts.first?.facts == "2.0")
    }

    @Test func atMostTwentyUpdatesAreKept() {
        let output = (0..<30).map { Self.entry(label: "U\($0)", title: "Update \($0)", version: "1") }.joined()
        #expect(MacOSUpdateCheck.parse(output).count == MacOSUpdateCheck.maxUpdates)
        #expect(MacOSUpdateCheck.maxUpdates == 20)
        // Reading stops at the cap: what follows is neither kept nor counted as dropped.
        let hostile = output + String(repeating: "* Label: x\n", count: 1000)
        #expect(MacOSUpdateCheck.parseCounting(hostile).dropped == 0)
        #expect(MacOSUpdateCheck.parseCounting(hostile).facts.count == 20)
    }

    // MARK: Disk pressure

    func disk(free: Int64, total: Int64? = 1000.gb, threshold: Int64 = 10.gb) -> SuggestionFact? {
        DiskPressureCheck.fact(free: free, total: total, threshold: threshold)
    }

    @Test func diskIsSoonUnderTheThresholdAndUrgentUnderHalfOfIt() {
        #expect(disk(free: 9.gb)?.urgency == .soon)
        #expect(disk(free: 4.gb)?.urgency == .urgent)
        #expect(disk(free: 5.gb)?.urgency == .soon)
        #expect(disk(free: 11.gb) == nil)
        #expect(disk(free: 10.gb) == nil)
        #expect(disk(free: 9.gb) == SuggestionFact(
            kind: .diskPressure, subject: "home", projectPath: nil, title: "Only 9 GB free on the Studio",
            detail: "9 GB of 1000 GB free, under the 10 GB that sessions and builds need. Review clean-up to free space.",
            urgency: .soon, facts: "soon", action: .reviewCleanup))
    }

    /// So a dismissal returns only when things get materially worse, not with every byte.
    @Test func diskFactsChangeOnlyWithTheUrgencyBand() {
        #expect(disk(free: 9.gb + 1) == disk(free: 9.gb + 999_999_999))
        #expect(disk(free: 9.gb)?.facts == disk(free: 5.gb)?.facts)
        #expect(disk(free: 9.gb - 1)?.title == "Only 8 GB free on the Studio")
        #expect(disk(free: 4.gb)?.facts == "urgent")
    }

    @Test func anUnknownTotalANegativeFreeAndNoThresholdAreHandled() {
        #expect(disk(free: 3.gb, total: nil)?.detail
            == "3 GB free, under the 10 GB that sessions and builds need. Review clean-up to free space.")
        #expect(disk(free: -5)?.title == "Only 0 GB free on the Studio")
        #expect(disk(free: -5)?.facts == "urgent")
        #expect(disk(free: -5)?.urgency == .urgent)
        #expect(disk(free: 0, threshold: 0) == nil)
        #expect(disk(free: 0, threshold: -1) == nil)
    }

    // MARK: Clean-up to review

    @Test func cleanupToReviewIsOneItemWithItsTotalOrNothing() {
        #expect(CleanupReviewCheck.fact(needsReviewBytes: 0) == nil)
        #expect(CleanupReviewCheck.fact(needsReviewBytes: -1) == nil)
        #expect(CleanupReviewCheck.fact(needsReviewBytes: 2_000_000_000)?.title == "2 GB of leftovers are worth a look")
        #expect(CleanupReviewCheck.fact(needsReviewBytes: 2_000_000_000) == SuggestionFact(
            kind: .cleanupReview, subject: "leftovers", projectPath: nil, title: "2 GB of leftovers are worth a look",
            detail: "Housekeeping found 2.0 GB of leftovers it does not remove by itself. Look through them in Housekeeping.",
            urgency: .info, facts: "1-5 GB", action: .reviewCleanup))
    }

    @Test func cleanupSizesAreWholeUnitsAndSmallAmountsAreNotWorthALook() {
        #expect(CleanupReviewCheck.fact(needsReviewBytes: 2_900_000_000)?.title == "2 GB of leftovers are worth a look")
        #expect(CleanupReviewCheck.fact(needsReviewBytes: 320_500_000)?.title == "320 MB of leftovers are worth a look")
        #expect(CleanupReviewCheck.fact(needsReviewBytes: CleanupReviewCheck.minimumBytes) != nil)
        #expect(CleanupReviewCheck.fact(needsReviewBytes: CleanupReviewCheck.minimumBytes - 1) == nil)
    }

    @Test func cleanupFactsAreCoarseTiersSoADismissalHoldsUntilTheTierChanges() {
        let tiers: [(Int64, String)] = [
            (100_000_000, "<1 GB"), (999_999_999, "<1 GB"), (1_000_000_000, "1-5 GB"), (4_999_999_999, "1-5 GB"),
            (5_000_000_000, "5-20 GB"), (19_999_999_999, "5-20 GB"), (20_000_000_000, "20+ GB"), (900_000_000_000, "20+ GB"),
        ]
        for (bytes, tier) in tiers { #expect(CleanupReviewCheck.fact(needsReviewBytes: bytes)?.facts == tier) }
        #expect(CleanupReviewCheck.fact(needsReviewBytes: 320_600_000)?.detail.contains("321 MB") == true)
    }
}
