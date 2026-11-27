import AppKit
import MCProtocol
import SwiftTerm
import SwiftUI

/// The process a live view runs: an executable and its argument array.
public struct TerminalCommand: Equatable, Sendable {
    public static let tmuxServer = "mission-control"
    static let maxNameLength = 64
    private static let nameScalars = Set("abcdefghijklmnopqrstuvwxyz0123456789-".unicodeScalars)

    public let executable: String
    public let arguments: [String]

    /// Attaches to tmux session `sessionName` exactly (the `=` prefix stops tmux
    /// from prefix-matching another session), over ssh when `host` is set.
    ///
    /// Returns nil unless the name is 1…64 characters of `[a-z0-9-]` and passes
    /// `ShellQuote.isSafeRemoteArgument`, since it ends up in a remote shell string.
    public static func attach(sessionName name: String, host: HostAddress?) -> TerminalCommand? {
        guard isValidSessionName(name), ShellQuote.isSafeRemoteArgument(name) else { return nil }
        let target = "=" + name
        guard let host else {
            return TerminalCommand(
                executable: "/usr/bin/env",
                arguments: ["tmux", "-L", tmuxServer, "attach", "-t", target]
            )
        }
        return TerminalCommand(
            executable: "/usr/bin/ssh",
            arguments: ["-t", "--", host.value, "tmux -L \(tmuxServer) attach -t " + ShellQuote.quote(target)]
        )
    }

    static func isValidSessionName(_ name: String) -> Bool {
        (1...maxNameLength).contains(name.unicodeScalars.count)
            && name.unicodeScalars.allSatisfy(nameScalars.contains)
    }
}

/// Starts a command in a terminal view. Tests inject one that records instead.
public struct TerminalLauncher: Sendable {
    public let start: @MainActor @Sendable (LocalProcessTerminalView, TerminalCommand) -> Void

    public init(start: @escaping @MainActor @Sendable (LocalProcessTerminalView, TerminalCommand) -> Void) {
        self.start = start
    }

    public static let live = TerminalLauncher { view, command in
        view.startProcess(executable: command.executable, args: command.arguments)
    }
}

extension EnvironmentValues {
    @Entry public var terminalLauncher: TerminalLauncher = .live
}

/// A real terminal attached to the session's tmux window, or an error state when
/// the session name is not safe to put on a command line.
struct TerminalPane: View {
    @Environment(\.terminalLauncher) private var launcher
    let sessionName: String
    let host: HostAddress?

    var body: some View {
        if let command = TerminalCommand.attach(sessionName: sessionName, host: host) {
            TerminalHostView(command: command, launcher: launcher)
        } else {
            EmptyStateView(
                symbol: "exclamationmark.triangle",
                title: "Can’t open this session",
                message: "Its name has characters that are not safe to pass to tmux, so the live view stays closed."
            )
        }
    }
}

/// Hosts SwiftTerm's `LocalProcessTerminalView`.
struct TerminalHostView: NSViewRepresentable {
    static let background = NSColor(srgbRed: 0.03, green: 0.035, blue: 0.045, alpha: 1)
    static let foreground = NSColor(srgbRed: 0.9, green: 0.91, blue: 0.93, alpha: 1)

    let command: TerminalCommand
    let launcher: TerminalLauncher

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        makeTerminal()
    }

    func makeTerminal() -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: .zero)
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        view.nativeBackgroundColor = Self.background
        view.nativeForegroundColor = Self.foreground
        view.wantsLayer = true
        view.layer?.backgroundColor = Self.background.cgColor
        launcher.start(view, command)
        return view
    }

    func updateNSView(_ nsView: LocalProcessTerminalView, context: Context) {}

    static func dismantleNSView(_ nsView: LocalProcessTerminalView, coordinator: Void) {
        nsView.terminate()
    }
}
