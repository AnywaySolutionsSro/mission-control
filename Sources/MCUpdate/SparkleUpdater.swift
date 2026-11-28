import AppKit
import Foundation
import Observation
import Sparkle

/// The Sparkle 2 updater with its standard UI, started only when Info.plist passes
/// `UpdateConfiguration` (so a development build, or a weakened build, never updates).
///
/// `SPUUpdater` is used directly rather than `SPUStandardUpdaterController` (which wraps the
/// same two objects) because its `start()` throws instead of showing the user an alert.
@MainActor
@Observable
public final class SparkleUpdater: Updater {
    public private(set) var canCheckForUpdates = false
    public var hasPostponedUpdate: Bool { postponedInstall != nil }
    private var postponedInstall: (() -> Void)?
    @ObservationIgnored let updater: SPUUpdater
    @ObservationIgnored let delegate: SparkleDelegate
    @ObservationIgnored private let userDriver: SPUStandardUserDriver
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// - Parameters:
    ///   - notice: the pending-decisions line for the update prompt, or nil.
    ///   - prompts: makes the restart confirmation (replaced in tests).
    ///   - gate: may refuse an update check before anything is fetched (tests refuse all).
    public init(
        bundle: Bundle,
        notice: @escaping @MainActor () -> String?,
        prompts: any RestartPromptMaking = RestartAlerts(),
        gate: any UpdateCheckGate = AllowUpdateChecks()
    ) {
        delegate = SparkleDelegate(notice: notice, prompts: prompts, gate: gate)
        userDriver = SPUStandardUserDriver(hostBundle: bundle, delegate: delegate)
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: userDriver, delegate: delegate)
        delegate.onPostpone = { [weak self] install in self?.postponedInstall = install }
        observation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
    }

    /// The updater for this app, or nil (with the reason logged) when updates stay off.
    public static func live(
        bundle: Bundle = .main,
        notice: @escaping @MainActor () -> String?,
        log: @MainActor (String) -> Void,
        gate: any UpdateCheckGate = AllowUpdateChecks()
    ) -> SparkleUpdater? {
        let configuration: UpdateConfiguration
        do {
            configuration = try UpdateConfiguration.validate(bundle.infoDictionary)
        } catch {
            log("updates: disabled, \(error.message)")
            return nil
        }
        let updater = SparkleUpdater(bundle: bundle, notice: notice, gate: gate)
        do {
            try updater.start()
        } catch {
            log("updates: disabled, Sparkle did not start: \(error.localizedDescription)")
            return nil
        }
        log("updates: checking \(configuration.feedURL.absoluteString) daily")
        return updater
    }

    /// Starts the scheduled checks. A feed URL left in user defaults by an old API is
    /// dropped (the delegate pins the feed in any case).
    func start() throws {
        _ = updater.clearFeedURLFromUserDefaults()
        try updater.start()
    }

    public var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    public func checkForUpdates() {
        updater.checkForUpdates()
    }

    public func installPostponedUpdate() {
        let install = postponedInstall
        postponedInstall = nil
        install?()
    }
}

/// Decides whether an update check may run at all; Sparkle asks before fetching the feed.
@MainActor
public protocol UpdateCheckGate {
    func mayCheck() -> Bool
}

/// The app's gate: every scheduled or manual check may run.
public struct AllowUpdateChecks: UpdateCheckGate {
    public init() {}

    public func mayCheck() -> Bool {
        true
    }
}

/// A modal question; `NSAlert` is one.
@MainActor
public protocol RestartPrompt: AnyObject {
    func runModal() -> NSApplication.ModalResponse
}

extension NSAlert: RestartPrompt {}

/// Makes the "restart over pending decisions?" prompt.
@MainActor
public protocol RestartPromptMaking {
    func prompt(notice: String) -> any RestartPrompt
}

/// The real prompt: an alert whose first button installs and restarts now, and whose
/// second leaves the update to be installed when the app quits.
public struct RestartAlerts: RestartPromptMaking {
    public init() {}

    public func prompt(notice: String) -> any RestartPrompt {
        let alert = NSAlert()
        alert.messageText = "Install the update and restart?"
        alert.informativeText = notice
        alert.addButton(withTitle: "Install & Restart Now")
        alert.addButton(withTitle: "Install on Quit")
        return alert
    }
}

/// Pins the feed, gates checks, adds the pending decisions to the update prompt and asks
/// before restarting over them.
@MainActor
final class SparkleDelegate: NSObject {
    private let notice: @MainActor () -> String?
    private let prompts: any RestartPromptMaking
    private let gate: any UpdateCheckGate
    /// Receives Sparkle's install handler when the user picks "Install on Quit".
    var onPostpone: (@MainActor (@escaping () -> Void) -> Void)?

    init(notice: @escaping @MainActor () -> String?, prompts: any RestartPromptMaking, gate: any UpdateCheckGate) {
        self.notice = notice
        self.prompts = prompts
        self.gate = gate
    }
}

extension SparkleDelegate: @MainActor SPUStandardUserDriverDelegate {
    /// A second mention of the notice: in plain-text or Markdown release notes, when the
    /// update has them. The restart alert below is the one that is always shown.
    func standardUserDriverWillShowReleaseNotesText(
        _ releaseNotes: NSAttributedString,
        forUpdate update: SUAppcastItem,
        withBundleDisplayVersion bundleDisplayVersion: String,
        bundleVersion: String
    ) -> NSAttributedString? {
        guard let notice = notice() else { return nil }
        let text = NSMutableAttributedString(
            string: "\(notice)\n\n",
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]
        )
        text.append(releaseNotes)
        return text
    }
}

extension SparkleDelegate: @MainActor SPUUpdaterDelegate {
    /// The feed always comes from here, so neither a `-SUFeedURL` argument nor a
    /// `defaults write` can point the updater elsewhere (Sparkle reads defaults first).
    func feedURLString(for updater: SPUUpdater) -> String? {
        UpdateConfiguration.feedURL.absoluteString
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard gate.mayCheck() else {
            throw NSError(domain: "MissionControl.Update", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Update checks are turned off.",
            ])
        }
    }

    /// With decisions pending the restart always waits for the user. "Install & Restart Now"
    /// lets Sparkle go ahead; "Install on Quit" keeps the handler for a restart later.
    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        guard let notice = notice() else { return false }
        guard prompts.prompt(notice: notice).runModal() != .alertFirstButtonReturn else { return false }
        onPostpone?(installHandler)
        return true
    }
}
