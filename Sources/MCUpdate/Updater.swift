/// The app's view of the self-updater, so app logic is tested with a fake.
@MainActor
public protocol Updater: AnyObject {
    /// Checks now and reports the result to the user ("Check for Updates…").
    func checkForUpdates()
    /// False while a check or an update is already running, or before the updater started.
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get }
    /// An update the user chose to "Install on Quit" is ready and waiting.
    var hasPostponedUpdate: Bool { get }
    /// Installs the waiting update now and restarts the app.
    func installPostponedUpdate()
}
