import MCUI
import SwiftUI
import UserNotifications

@main
enum Main {
    @MainActor static func main() {
        let options = Result { () throws(LaunchOptionsError) in try LaunchOptions.current() }
        if HeadlessHost.launch(
            options: options, executable: Bundle.main.executableURL,
            until: TerminationSignals.waitForTermination, report: HeadlessHost.standardError, exit: { exit($0) }
        ) { dispatchMain() }
        MissionControlApp.main()
    }
}

struct MissionControlApp: App {
    @State private var shell = AppShell(environment: .live(notifications: UNUserNotificationCenter.current))

    var body: some Scene {
        Window("AI Mission Control", id: AppShell.windowID) { ShellView(shell: shell) }
            .commands { AppCommands(shell: shell) }
        MenuBarExtra {
            MenuBarView(model: shell.model, lock: shell.lock, onOpen: shell.openWindow)
        } label: {
            MenuBarLabel(shell: shell)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(shell: shell) }
    }
}
