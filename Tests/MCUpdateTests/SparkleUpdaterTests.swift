import AppKit
import Foundation
import Sparkle
import Testing
@testable import MCUpdate

/// A throwaway app bundle with its own Info.plist. All test bundles share one defaults
/// domain (Sparkle's SUDefaultsDomain), emptied whenever a bundle goes away.
final class TestBundle {
    static let defaultsDomain = "test.missioncontrol.updater"
    let directory: URL
    let identifier = "test.missioncontrol.updater.\(UUID().uuidString)"
    let bundle: Bundle

    init(_ changes: [String: Any?] = [:], version: String? = "1") throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-updater-\(UUID().uuidString)")
        let contents = directory.appendingPathComponent("Test.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info = validInfo(changes)
        info["CFBundleIdentifier"] = identifier
        info["SUDefaultsDomain"] = Self.defaultsDomain
        info["CFBundleName"] = "Test"
        info["CFBundlePackageType"] = "APPL"
        info["CFBundleVersion"] = version
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        bundle = try #require(Bundle(url: directory.appendingPathComponent("Test.app")))
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: Self.defaultsDomain)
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
        #expect(SparkleUpdater.live(bundle: test.bundle, notice: { nil }, log: { logged.append($0) }) == nil)
        #expect(logged.count == 1)
        #expect(logged.first?.hasPrefix("updates: disabled, Sparkle did not start: ") == true)
    }

    @Test func aValidBundleStartsTheUpdater() async throws {
        let test = try TestBundle()
        var logged: [String] = []
        let started = SparkleUpdater.live(bundle: test.bundle, notice: { nil }, log: { logged.append($0) })
        let updater = try #require(started)
        #expect(logged == ["updates: checking \(UpdateConfiguration.feedURL.absoluteString) daily"])
        #expect(updater.canCheckForUpdates)
        #expect(updater.automaticallyChecksForUpdates)
        #expect(updater.updater.feedURL == UpdateConfiguration.feedURL)
        #expect(!updater.updater.automaticallyDownloadsUpdates)
        #expect(!updater.updater.allowsAutomaticUpdates)
        #expect(updater.updater.updateCheckInterval == 86400)
        // Sparkle starts its cycle on the next main-queue turn and writes its defaults then;
        // let it, so the bundle's cleanup removes them.
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test func anUnstartedUpdaterCannotCheck() throws {
        let test = try TestBundle()
        let updater = SparkleUpdater(bundle: test.bundle, notice: { nil })
        #expect(!updater.canCheckForUpdates)
        // Sparkle only logs when it has not been started: nothing is fetched or shown.
        updater.checkForUpdates()
        #expect(!updater.canCheckForUpdates)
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
    }

    @Test func pendingDecisionsAreShownBeforeTheRestart() throws {
        let test = try TestBundle()
        let notice = "1 decision is pending — it will survive the restart."
        let alerts = FakePrompts(answer: .alertFirstButtonReturn)
        let updater = SparkleUpdater(bundle: test.bundle, notice: { notice }, prompts: alerts)
        let postponed = updater.delegate.updater(
            updater.updater, shouldPostponeRelaunchForUpdate: SUAppcastItem.empty(), untilInvokingBlock: {}
        )
        #expect(!postponed)
        #expect(alerts.notices == [notice])
    }

    @Test func laterPostponesTheRestart() throws {
        let test = try TestBundle()
        let alerts = FakePrompts(answer: .alertSecondButtonReturn)
        let updater = SparkleUpdater(bundle: test.bundle, notice: { "2 decisions are pending" }, prompts: alerts)
        let postponed = updater.delegate.updater(
            updater.updater, shouldPostponeRelaunchForUpdate: SUAppcastItem.empty(), untilInvokingBlock: {}
        )
        #expect(postponed)
        #expect(alerts.notices.count == 1)
    }

    @Test func theRealPromptIsAnAlertWhoseFirstButtonInstalls() throws {
        let notice = "1 decision is pending — it will survive the restart."
        let alert = try #require(RestartAlerts().prompt(notice: notice) as? NSAlert)
        #expect(alert.messageText == "Install the update and restart?")
        #expect(alert.informativeText == notice)
        #expect(alert.buttons.map(\.title) == ["Install & Restart", "Later"])
    }
}
