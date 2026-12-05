import AppKit
import Foundation
import Sparkle
import Testing
@testable import MCUpdate

/// A throwaway app bundle with its own Info.plist.
///
/// Sparkle keeps its state in the bundle's `SUDefaultsDomain`. Here that is an absolute path
/// inside the bundle's temporary directory (CFPreferences stores a path domain at
/// `<path>.plist`), so nothing is written to the user's ~/Library/Preferences. The domain is
/// seeded with a last-check time of now, so Sparkle schedules its first check a day away.
final class TestBundle {
    let directory: URL
    let identifier = "test.missioncontrol.updater.\(UUID().uuidString)"
    let defaultsDomain: String
    let bundle: Bundle

    init(_ changes: [String: Any?] = [:], version: String? = "1") throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-updater-\(UUID().uuidString)")
        defaultsDomain = directory.appendingPathComponent("defaults").path
        let contents = directory.appendingPathComponent("Test.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info = validInfo(changes)
        info["CFBundleIdentifier"] = identifier
        info["SUDefaultsDomain"] = defaultsDomain
        info["CFBundleName"] = "Test"
        info["CFBundlePackageType"] = "APPL"
        info["CFBundleVersion"] = version
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        bundle = try #require(Bundle(url: directory.appendingPathComponent("Test.app")))
        defaults.set(Date(), forKey: "SULastCheckTime")
    }

    var defaults: UserDefaults {
        UserDefaults(suiteName: defaultsDomain)!
    }

    deinit {
        defaults.removePersistentDomain(forName: defaultsDomain)
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A prompt that answers with a fixed button.
@MainActor
final class FakePrompt: RestartPrompt {
    let answer: NSApplication.ModalResponse

    init(answer: NSApplication.ModalResponse) {
        self.answer = answer
    }

    func runModal() -> NSApplication.ModalResponse {
        answer
    }
}

/// Records the notices it was asked to show.
@MainActor
final class FakePrompts: RestartPromptMaking {
    var notices: [String] = []
    let answer: NSApplication.ModalResponse

    init(answer: NSApplication.ModalResponse) {
        self.answer = answer
    }

    func prompt(notice: String) -> any RestartPrompt {
        notices.append(notice)
        return FakePrompt(answer: answer)
    }
}

/// Refuses every update check, so no test can reach the network, and counts the attempts.
@MainActor
final class NoNetwork: UpdateCheckGate {
    var attempts = 0

    func mayCheck() -> Bool {
        attempts += 1
        return false
    }
}

@MainActor
@Suite(.serialized)
struct SparkleUpdaterTests {
    @Test func aDevelopmentBuildHasNoUpdater() throws {
        let test = try TestBundle(["SUPublicEDKey": UpdateConfiguration.publicKeyPlaceholder])
        var logged: [String] = []
        let updater = SparkleUpdater.live(bundle: test.bundle, notice: { nil }, log: { logged.append($0) })
        #expect(updater == nil)
        #expect(logged == ["updates: disabled, no Sparkle public key in Info.plist (development build)"])
    }

    @Test func anUnsafeConfigurationHasNoUpdater() throws {
        let test = try TestBundle(["SUFeedURL": "http://example.com/appcast.xml"])
        var logged: [String] = []
        #expect(SparkleUpdater.live(bundle: test.bundle, notice: { nil }, log: { logged.append($0) }) == nil)
        #expect(logged == ["updates: disabled, the update feed must be an HTTPS URL"])
    }

    @Test func aBundleSparkleRefusesHasNoUpdater() throws {
        let test = try TestBundle(version: nil)
        var logged: [String] = []
        let gate = NoNetwork()
        #expect(SparkleUpdater.live(bundle: test.bundle, notice: { nil }, log: { logged.append($0) }, gate: gate) == nil)
        #expect(logged.count == 1)
        #expect(logged.first?.hasPrefix("updates: disabled, Sparkle did not start: ") == true)
        #expect(gate.attempts == 0)
    }

    @Test func aValidBundleStartsTheUpdaterWithoutCheckingYet() async throws {
        let test = try TestBundle()
        var logged: [String] = []
        let gate = NoNetwork()
        let started = SparkleUpdater.live(bundle: test.bundle, notice: { nil }, log: { logged.append($0) }, gate: gate)
        let updater = try #require(started)
        #expect(logged == ["updates: checking \(UpdateConfiguration.feedURL.absoluteString) daily"])
        #expect(updater.canCheckForUpdates)
        #expect(updater.automaticallyChecksForUpdates)
        #expect(updater.updater.feedURL == UpdateConfiguration.feedURL)
        #expect(!updater.updater.automaticallyDownloadsUpdates)
        #expect(!updater.updater.allowsAutomaticUpdates)
        #expect(updater.updater.updateCheckInterval == 86400)
        // Settings turns the daily check off and on again through Sparkle.
        updater.automaticallyChecksForUpdates = false
        #expect(!updater.updater.automaticallyChecksForUpdates)
        updater.automaticallyChecksForUpdates = true
        #expect(updater.updater.automaticallyChecksForUpdates)
        // Sparkle starts its cycle on the next main-queue turn; the seeded last-check time
        // puts the first check a day away, so no check is even attempted.
        try await Task.sleep(for: .milliseconds(500))
        #expect(gate.attempts == 0)
        #expect(!FileManager.default.fileExists(atPath: Self.userPreferences(test.identifier)))
    }

    @Test func aCheckIsRefusedByTheGateBeforeAnyRequest() async throws {
        let test = try TestBundle()
        let gate = NoNetwork()
        let updater = SparkleUpdater(bundle: test.bundle, notice: { nil }, gate: gate)
        try updater.start()
        // A background check (no UI): Sparkle asks the delegate before fetching the feed.
        updater.updater.checkForUpdatesInBackground()
        try await Task.sleep(for: .milliseconds(300))
        #expect(gate.attempts == 1)
    }

    @Test func theRealGateAllowsChecks() {
        #expect(AllowUpdateChecks().mayCheck())
    }

    /// The delegate's answer to Sparkle, asked directly (no check is started).
    @Test func theDelegateFollowsTheGate() throws {
        let test = try TestBundle()
        let allowing = SparkleUpdater(bundle: test.bundle, notice: { nil })
        try allowing.delegate.updater(allowing.updater, mayPerform: .updates)
        let refusing = SparkleUpdater(bundle: test.bundle, notice: { nil }, gate: NoNetwork())
        #expect(throws: (any Error).self) {
            try refusing.delegate.updater(refusing.updater, mayPerform: .updatesInBackground)
        }
    }

    @Test func theFeedIsPinnedAgainstUserDefaults() throws {
        let test = try TestBundle()
        test.defaults.set("https://attacker.example/appcast.xml", forKey: "SUFeedURL")
        let updater = SparkleUpdater(bundle: test.bundle, notice: { nil }, gate: NoNetwork())
        #expect(updater.updater.feedURL == UpdateConfiguration.feedURL)
        #expect(updater.delegate.feedURLString(for: updater.updater) == UpdateConfiguration.feedURL.absoluteString)
    }

    @Test func anUnstartedUpdaterCannotCheck() throws {
        let test = try TestBundle()
        let gate = NoNetwork()
        let updater = SparkleUpdater(bundle: test.bundle, notice: { nil }, gate: gate)
        #expect(!updater.canCheckForUpdates)
        // Sparkle only logs when it has not been started: nothing is fetched or shown.
        updater.checkForUpdates()
        #expect(!updater.canCheckForUpdates)
        #expect(gate.attempts == 0)
    }

    @Test func releaseNotesAreLeftAloneWithoutPendingDecisions() throws {
        let test = try TestBundle()
        let updater = SparkleUpdater(bundle: test.bundle, notice: { nil })
        let notes = NSAttributedString(string: "Fixes.")
        let shown = updater.delegate.standardUserDriverWillShowReleaseNotesText(
            notes, forUpdate: SUAppcastItem.empty(), withBundleDisplayVersion: "1.0", bundleVersion: "1"
        )
        #expect(shown == nil)
    }

    @Test func releaseNotesLeadWithThePendingDecisions() throws {
        let test = try TestBundle()
        let notice = "3 decisions are pending — they will survive the restart."
        let updater = SparkleUpdater(bundle: test.bundle, notice: { notice })
        let shown = updater.delegate.standardUserDriverWillShowReleaseNotesText(
            NSAttributedString(string: "Fixes."), forUpdate: SUAppcastItem.empty(),
            withBundleDisplayVersion: "1.0", bundleVersion: "1"
        )
        #expect(shown?.string == "\(notice)\n\nFixes.")
    }

    @Test func theRestartGoesAheadWithoutPendingDecisions() throws {
        let test = try TestBundle()
        let alerts = FakePrompts(answer: .alertFirstButtonReturn)
        let updater = SparkleUpdater(bundle: test.bundle, notice: { nil }, prompts: alerts)
        var installs = 0
        let postponed = updater.delegate.updater(
            updater.updater, shouldPostponeRelaunchForUpdate: SUAppcastItem.empty(), untilInvokingBlock: { installs += 1 }
        )
        #expect(!postponed)
        #expect(alerts.notices.isEmpty)
        #expect(installs == 0)
        #expect(!updater.hasPostponedUpdate)
    }

    /// The alert is the guaranteed place for the notice: it is shown whether or not the
    /// update had release notes (the release-notes line is only a second mention).
    @Test func pendingDecisionsAlwaysGetTheRestartAlert() throws {
        let test = try TestBundle()
        let notice = "1 decision is pending — it will survive the restart."
        let alerts = FakePrompts(answer: .alertFirstButtonReturn)
        let updater = SparkleUpdater(bundle: test.bundle, notice: { notice }, prompts: alerts)
        var installs = 0
        let postponed = updater.delegate.updater(
            updater.updater, shouldPostponeRelaunchForUpdate: SUAppcastItem.empty(), untilInvokingBlock: { installs += 1 }
        )
        #expect(!postponed) // "Install & Restart Now": Sparkle goes ahead at once
        #expect(alerts.notices == [notice])
        #expect(installs == 0)
        #expect(!updater.hasPostponedUpdate)
    }

    @Test func installOnQuitKeepsTheHandlerForARestartLater() throws {
        let test = try TestBundle()
        let alerts = FakePrompts(answer: .alertSecondButtonReturn)
        let updater = SparkleUpdater(bundle: test.bundle, notice: { "2 decisions are pending" }, prompts: alerts)
        var installs = 0
        let postponed = updater.delegate.updater(
            updater.updater, shouldPostponeRelaunchForUpdate: SUAppcastItem.empty(), untilInvokingBlock: { installs += 1 }
        )
        #expect(postponed)
        #expect(alerts.notices.count == 1)
        #expect(updater.hasPostponedUpdate)
        #expect(installs == 0)

        updater.installPostponedUpdate()
        #expect(installs == 1)
        #expect(!updater.hasPostponedUpdate)
        updater.installPostponedUpdate()
        #expect(installs == 1)
    }

    @Test func theRealPromptIsAnAlertWhoseFirstButtonInstallsNow() throws {
        let notice = "1 decision is pending — it will survive the restart."
        let alert = try #require(RestartAlerts().prompt(notice: notice) as? NSAlert)
        #expect(alert.messageText == "Install the update and restart?")
        #expect(alert.informativeText == notice)
        #expect(alert.buttons.map(\.title) == ["Install & Restart Now", "Install on Quit"])
    }

    static func userPreferences(_ domain: String) -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(domain).plist").path
    }
}
