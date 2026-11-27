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
    @ObservationIgnored let updater: SPUUpdater
    @ObservationIgnored let delegate: SparkleDelegate
    @ObservationIgnored private let userDriver: SPUStandardUserDriver
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// - Parameters:
    ///   - notice: the pending-decisions line for the update prompt, or nil.
    ///   - prompts: makes the restart confirmation (replaced in tests).
    public init(
        bundle: Bundle,
        notice: @escaping @MainActor () -> String?,
        prompts: any RestartPromptMaking = RestartAlerts()
    ) {
        delegate = SparkleDelegate(notice: notice, prompts: prompts)
        userDriver = SPUStandardUserDriver(hostBundle: bundle, delegate: delegate)
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: userDriver, delegate: delegate)
        observation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
    }

    /// The updater for this app, or nil (with the reason logged) when updates stay off.
    public static func live(
        bundle: Bundle = .main,
        notice: @escaping @MainActor () -> String?,
        log: @MainActor (String) -> Void
    ) -> SparkleUpdater? {
        let configuration: UpdateConfiguration
        do {
            configuration = try UpdateConfiguration.validate(bundle.infoDictionary)
        } catch {
            log("updates: disabled, \(error.message)")
            return nil
        }
        let updater = SparkleUpdater(bundle: bundle, notice: notice)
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
    /// dropped, so only the signed Info.plist decides where updates come from.
    func start() throws {
        _ = updater.clearFeedURLFromUserDefaults()
        try updater.start()
    }

    public var automaticallyChecksForUpdates: Bool {
        updater.automaticallyChecksForUpdates
    }

    public func checkForUpdates() {
        updater.checkForUpdates()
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

/// The real prompt: an alert whose first button installs and restarts.
public struct RestartAlerts: RestartPromptMaking {
    public init() {}

    public func prompt(notice: String) -> any RestartPrompt {
        let alert = NSAlert()
        alert.messageText = "Install the update and restart?"
        alert.informativeText = notice
        alert.addButton(withTitle: "Install & Restart")
        alert.addButton(withTitle: "Later")
        return alert
    }
}

/// Adds the pending decisions to the update prompt and asks before restarting over them.
@MainActor
final class SparkleDelegate: NSObject {
    private let notice: @MainActor () -> String?
    private let prompts: any RestartPromptMaking

    init(notice: @escaping @MainActor () -> String?, prompts: any RestartPromptMaking) {
        self.notice = notice
        self.prompts = prompts
    }
}

extension SparkleDelegate: @MainActor SPUStandardUserDriverDelegate {
    /// The update prompt's release notes (plain text or Markdown) lead with the notice.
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
    /// With decisions pending, the restart waits for the user: "Later" postpones it.
    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        guard let notice = notice() else { return false }
        return prompts.prompt(notice: notice).runModal() != .alertFirstButtonReturn
    }
}
