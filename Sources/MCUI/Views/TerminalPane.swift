import AppKit
import MCClient
import MCProtocol
import SwiftTerm
import SwiftUI

/// What the live view needs from the machine: environment variables and a way to
/// tell whether a file is executable. Injected so tests can describe any machine.
public struct TerminalSystem: Sendable {
    public let variables: [String: String]
    public let isExecutable: @Sendable (String) -> Bool

    public init(variables: [String: String], isExecutable: @escaping @Sendable (String) -> Bool) {
        self.variables = variables
        self.isExecutable = isExecutable
    }

    public static let current = TerminalSystem(
        variables: ProcessInfo.processInfo.environment,
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
    )
}

public enum TerminalCommandError: Error, Equatable, Sendable {
    case unsafeSessionName
    case tmuxNotFound
    /// The app's SSH key is required but missing.
    case keyUnavailable
}

/// The process a live view runs: an executable, its argument array and its environment.
public struct TerminalCommand: Equatable, Sendable {
    public static let tmuxServer = "mission-control"
    static let maxNameLength = 64
    /// Homebrew's prefixes, which an app launched from Finder does not have on PATH.
    static let extraPath = "/opt/homebrew/bin:/usr/local/bin"
    static let defaultPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    static let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"]
    /// Passed through from the app's environment when set; nothing else leaks.
    static let passedVariables = ["HOME", "SSH_AUTH_SOCK", "USER", "LOGNAME"]
    private static let nameScalars = Set("abcdefghijklmnopqrstuvwxyz0123456789-".unicodeScalars)

    public let executable: String
    public let arguments: [String]
    /// `KEY=value` entries for the child process.
    public let environment: [String]

    public init(executable: String, arguments: [String], environment: [String] = []) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    /// Attaches to tmux session `sessionName` exactly (the `=` prefix stops tmux
    /// from prefix-matching another session), over ssh when `host` is set.
    ///
    /// The name must be 1…64 characters of `[a-z0-9-]` and pass
    /// `ShellQuote.isSafeRemoteArgument`, since it ends up in a remote shell string.
    /// With `sshOptions` (a client sharing one ssh master), the attach rides the shared
    /// connection with the common options; without, it is a plain `ssh -t`.
    ///
    /// With the app's key (`access`), ssh gets `SSHIdentity.options` (and that key's own
    /// shared master); the remote command stays the same and is what `mc-relay` recognises
    /// on the Studio.
    public static func attach(
        sessionName name: String,
        host: HostAddress?,
        system: TerminalSystem,
        sshOptions: SSHOptions? = nil,
        access: TerminalAccess = .personal,
        proof: PresenceProof? = nil
    ) -> Result<TerminalCommand, TerminalCommandError> {
        guard isValidSessionName(name), ShellQuote.isSafeRemoteArgument(name) else {
            return .failure(.unsafeSessionName)
        }
        let target = "=" + name
        let environment = environment(from: system.variables)
        if let host {
            let identity: SSHIdentity?
            switch access {
            case .personal: identity = nil
            case .app(let app): identity = app
            case .unavailable: return .failure(.keyUnavailable)
            }
            // With the app's key and a proof, `mc-relay`'s own attach command (SEC1 I1); without
            // a proof, the tmux command an older Studio's relay knows.
            let remote = identity != nil ? proof.map { $0.relayAttachCommand(window: name) } ?? legacyRemote(target) : legacyRemote(target)
            return .success(TerminalCommand(
                executable: "/usr/bin/ssh",
                arguments: sshOptions?.with(identity: identity).arguments(host: host, remoteCommand: remote, tty: true)
                    ?? ["-t"] + (identity?.options ?? []) + ["--", host.value, remote],
                environment: environment
            ))
        }
        guard let tmux = findTmux(system) else { return .failure(.tmuxNotFound) }
        return .success(TerminalCommand(
            executable: tmux,
            arguments: ["-L", tmuxServer, "attach", "-t", target],
            environment: environment
        ))
    }

    static func legacyRemote(_ target: String) -> String {
        "PATH=\(extraPath):$PATH tmux -L \(tmuxServer) attach -t " + ShellQuote.quote(target)
    }

    static func isValidSessionName(_ name: String) -> Bool {
        (1...maxNameLength).contains(name.unicodeScalars.count)
            && name.unicodeScalars.allSatisfy(nameScalars.contains)
    }

    /// Homebrew's tmux first, then the first `tmux` on the app's PATH.
    static func findTmux(_ system: TerminalSystem) -> String? {
        let onPath = (system.variables["PATH"] ?? "")
            .split(separator: ":")
            .map { String($0) + "/tmux" }
        return (tmuxCandidates + onPath).first(where: system.isExecutable)
    }

    static func environment(from variables: [String: String]) -> [String] {
        let path = extraPath + ":" + (variables["PATH"] ?? defaultPath)
        let fixed = ["PATH=" + path, "TERM=xterm-256color", "LANG=" + (variables["LANG"] ?? "en_US.UTF-8")]
        return fixed + passedVariables.compactMap { key in variables[key].map { key + "=" + $0 } }
    }
}

/// Starts a command in a terminal view. Tests inject one that records instead.
public struct TerminalLauncher: Sendable {
    public let start: @MainActor @Sendable (LocalProcessTerminalView, TerminalCommand) -> Void

    public init(start: @escaping @MainActor @Sendable (LocalProcessTerminalView, TerminalCommand) -> Void) {
        self.start = start
    }

    public static let live = TerminalLauncher { view, command in
        view.startProcess(executable: command.executable, args: command.arguments, environment: command.environment)
    }
}

/// How the terminal draws. SwiftTerm renders through Metal, which offscreen
/// snapshots cannot capture, so snapshot tests use `.preview`: a themed stand-in.
public enum TerminalSurface: Sendable {
    case live, preview
}

/// Terminal colours from the palette, per appearance.
struct TerminalTheme: Equatable {
    let background: NSColor
    let foreground: NSColor
    let caret: NSColor

    static func forScheme(_ scheme: ColorScheme) -> TerminalTheme {
        scheme == .dark
            ? TerminalTheme(
                background: Palette.nsColor(Palette.terminalDark, alpha: 1),
                foreground: Palette.nsColor(0xE4E5E8, alpha: 1),
                caret: Palette.nsColor(0x6AA6FF, alpha: 1)
            )
            : TerminalTheme(
                background: Palette.nsColor(Palette.terminalLight, alpha: 1),
                foreground: Palette.nsColor(0x17181B, alpha: 1),
                caret: Palette.nsColor(0x2563EB, alpha: 1)
            )
    }

    @MainActor func apply(to view: LocalProcessTerminalView) {
        view.nativeBackgroundColor = background
        view.nativeForegroundColor = foreground
        view.caretColor = caret
        view.layer?.backgroundColor = background.cgColor
    }
}

extension EnvironmentValues {
    @Entry public var terminalLauncher: TerminalLauncher = .live
    @Entry public var terminalSystem: TerminalSystem = .current
    @Entry public var terminalSurface: TerminalSurface = .live
    /// The client's shared ssh options for live terminals; nil opens a plain `ssh -t`.
    @Entry public var sshOptions: SSHOptions? = nil
    @Entry public var terminalAccess: TerminalAccess = .personal
    /// Proves presence for a laptop's attach through `mc-relay` (SEC1 I1); nil asks nothing.
    @Entry public var terminalProver: TerminalProver? = nil
}

/// What a live terminal on a laptop needs before it attaches to a Studio window.
public enum TerminalProof: Equatable, Sendable {
    /// The Studio asks for none (an older host).
    case notNeeded
    case proof(PresenceProof)
    /// No proof: the person declined, or this Mac has no approval key. The message says which.
    case refused(String)
}

/// Asks for the proof of `PresenceStatement.attach(window:)` (`AppModel.terminalProof`).
public struct TerminalProver: Sendable {
    public let prove: @MainActor @Sendable (String) async -> TerminalProof

    public init(prove: @escaping @MainActor @Sendable (String) async -> TerminalProof) {
        self.prove = prove
    }

    /// The prover the app's windows use: it asks `model` for the attach proof.
    static func proving(with model: AppModel) -> TerminalProver {
        TerminalProver { [model] in await model.terminalProof(window: $0) }
    }
}

/// A real terminal attached to the session's tmux window, or an error state.
struct TerminalPane: View {
    @Environment(\.terminalLauncher) private var launcher
    @Environment(\.terminalSystem) private var system
    @Environment(\.terminalSurface) private var surface
    @Environment(\.sshOptions) private var sshOptions
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalFont) private var font
    @Environment(\.terminalAccess) private var access
    @Environment(\.terminalProver) private var prover
    /// The raw session name: validated as-is, never a sanitized rewrite of it.
    let sessionName: String
    let host: HostAddress?
    /// The proof asked for this window, once answered.
    @State private var answer: (window: String, proof: TerminalProof)?

    static let confirmMessage = "Confirm with Touch ID to show the Studio’s terminal here."

    /// A laptop attaching with the app's key proves presence first (SEC1 I1).
    var needsProof: Bool {
        guard host != nil, prover != nil, case .app = access else { return false }
        return true
    }

    var body: some View {
        if needsProof, let prover {
            switch answer?.window == sessionName ? answer?.proof : nil {
            case nil:
                EmptyStateView(symbol: "touchid", title: "Confirm to show the terminal", message: Self.confirmMessage)
                    .task(id: sessionName) {
                        let window = sessionName
                        answer = (window, await prover.prove(window))
                    }
            case .refused(let message)?:
                EmptyStateView(symbol: "exclamationmark.triangle", title: "Can’t open this session", message: message)
            case .proof(let proof)?:
                // A proof is spent by the one attach it was made for: a terminal shown again
                // (after it left the screen) asks for a new one, and a new proof is a new
                // terminal view, never a reused one.
                terminal(proof: proof)
                    .id(proof.signature)
                    .onDisappear { answer = nil }
            case .notNeeded?:
                terminal(proof: nil)
            }
        } else {
            terminal(proof: nil)
        }
    }

    @ViewBuilder private func terminal(proof: PresenceProof?) -> some View {
        let theme = TerminalTheme.forScheme(colorScheme)
        switch TerminalCommand.attach(
            sessionName: sessionName, host: host, system: system, sshOptions: sshOptions, access: access, proof: proof) {
        case .success(let command):
            switch surface {
            case .live:
                TerminalHostView(command: command, launcher: launcher, theme: theme, font: font)
            case .preview:
                TerminalPreview(command: command, theme: theme)
            }
        case .failure(let error):
            EmptyStateView(
                symbol: "exclamationmark.triangle",
                title: "Can’t open this session",
                message: Self.message(for: error)
            )
        }
    }

    static func message(for error: TerminalCommandError) -> String {
        switch error {
        case .unsafeSessionName:
            "Its name has characters that are not safe to pass to tmux, so the live view stays closed."
        case .tmuxNotFound:
            "tmux isn’t installed on this Mac. Install it with Homebrew (brew install tmux)."
        case .keyUnavailable:
            "The app’s SSH key or the Studio’s pinned host key is missing. Set it up again in Settings › Security."
        }
    }
}

/// SwiftTerm's view, taking the keyboard when it appears and whenever it is clicked: you
/// type straight into the session. (While it shows, the window's shortcut focus steps
/// aside, see `AppModel.showsLiveTerminal`.)
final class FocusingTerminalView: LocalProcessTerminalView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        takeKeyboard()
    }

    /// Only the wheel goes to tmux (it scrolls the pane's history, `TmuxLockdown`); a click or
    /// a drag stays here, so dragging selects text as in any terminal.
    func local(_ handle: () -> Void) {
        let reporting = allowMouseReporting
        allowMouseReporting = false
        defer { allowMouseReporting = reporting }
        handle()
    }

    /// Clicks select text here: the text pointer, not the one SwiftTerm shows while the
    /// program (tmux, for the wheel) has the mouse.
    override func pointerCursor(modifiers: NSEvent.ModifierFlags) -> NSCursor { .iBeam }

    override func mouseUp(with event: NSEvent) { local { super.mouseUp(with: event) } }
    override func mouseDragged(with event: NSEvent) { local { super.mouseDragged(with: event) } }
    override func rightMouseDown(with event: NSEvent) { local { super.rightMouseDown(with: event) } }
    override func rightMouseUp(with event: NSEvent) { local { super.rightMouseUp(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { local { super.rightMouseDragged(with: event) } }
    override func otherMouseDown(with event: NSEvent) { local { super.otherMouseDown(with: event) } }
    override func otherMouseUp(with event: NSEvent) { local { super.otherMouseUp(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { local { super.otherMouseDragged(with: event) } }

    override func mouseDown(with event: NSEvent) {
        local { super.mouseDown(with: event) }
        takeKeyboard()
    }

    /// After the current event: SwiftUI moves its own focus while handling the click.
    func takeKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.firstResponder !== self else { return }
            window.makeFirstResponder(self)
        }
    }
}

/// Hosts SwiftTerm's `LocalProcessTerminalView`.
struct TerminalHostView: NSViewRepresentable {
    let command: TerminalCommand
    let launcher: TerminalLauncher
    let theme: TerminalTheme
    var font: TerminalFont = .standard

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        makeTerminal()
    }

    func makeTerminal() -> LocalProcessTerminalView {
        let view = FocusingTerminalView(frame: .zero)
        view.font = font.resolve()
        view.wantsLayer = true
        theme.apply(to: view)
        launcher.start(view, command)
        return view
    }

    func updateNSView(_ nsView: LocalProcessTerminalView, context: Context) {
        theme.apply(to: nsView)
        applyFont(to: nsView)
    }

    /// Only on a change: setting SwiftTerm's font re-measures and resizes the terminal.
    func applyFont(to view: LocalProcessTerminalView) {
        let resolved = font.resolve()
        if view.font != resolved {
            view.font = resolved
        }
    }

    static func dismantleNSView(_ nsView: LocalProcessTerminalView, coordinator: Void) {
        nsView.terminate()
    }
}

/// The snapshot stand-in: the themed terminal surface with the attach command.
struct TerminalPreview: View {
    let command: TerminalCommand
    let theme: TerminalTheme

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(verbatim: "$ " + ([command.executable] + command.arguments).joined(separator: " "))
                .foregroundStyle(Color(nsColor: theme.foreground).opacity(0.6))
            HStack(spacing: 0) {
                Text(verbatim: "$ ").foregroundStyle(Color(nsColor: theme.foreground))
                Rectangle()
                    .fill(Color(nsColor: theme.caret))
                    .frame(width: 7, height: 14)
            }
        }
        .font(Typography.monoSmall)
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: theme.background))
    }
}
