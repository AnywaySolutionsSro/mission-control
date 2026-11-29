import AppKit
import Foundation
import MCUI
import SwiftUI
import UserNotifications

@main
enum Main {
    @MainActor static func main() {
        // Before anything opens it: the data folder from before the rename moves to
        // `Octopod`, leaving a link at the old path for sessions still running.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let options = Result { () throws(LaunchOptionsError) in
            try LaunchOptions.current().withStandardFolder(support: support, log: AppLog.notice)
        }
        Startup.options = options
        if HeadlessHost.launch(
            options: options, executable: Bundle.main.executableURL,
            until: TerminationSignals.waitForTermination, report: HeadlessHost.standardError, exit: { exit($0) }
        ) { dispatchMain() }
        OctopodApp.main()
    }
}

/// What `Main` decided before the app's scenes exist.
@MainActor
enum Startup {
    static var options: Result<LaunchOptions, LaunchOptionsError> = Result { () throws(LaunchOptionsError) in
        try LaunchOptions.current()
    }
}

/// Holds quitting until what an Undo toast holds back has reached the host (or 2 s passed).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shell: AppShell?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shell = Self.shell else { return .terminateNow }
        Task {
            await shell.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct OctopodApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var shell: AppShell

    init() {
        let shell = AppShell(
            environment: .live(notifications: UNUserNotificationCenter.current, options: Startup.options))
        _shell = State(initialValue: shell)
        AppDelegate.shell = shell
    }

    var body: some Scene {
        Window("Octopod", id: AppShell.windowID) { ShellView(shell: shell) }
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
