import Foundation

/// One line of the remote-access readiness checklist.
public struct ReadinessItem: Identifiable, Equatable, Sendable {
    public enum State: Sendable, Equatable {
        case ok, warning, unknown
    }

    public let id: String
    public let title: String
    public let state: State
    public let detail: String
    /// The exact command that fixes it, for the user to copy and run; the app never runs it.
    public let fix: String?

    public init(id: String, title: String, state: State, detail: String, fix: String? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.fix = fix
    }
}

/// Reads (never writes) what decides whether the Studio stays reachable: power settings,
/// Remote Login, Tailscale, automatic login and FileVault. FileVault reads OK when off on
/// purpose: only then does the Mac restart and log in unattended; the details name the trade-off. Every read is a fixed command
/// with an argument array; output is bounded and parsed defensively, and anything that
/// cannot be read shows as unknown.
public struct ReadinessProbe: Sendable {
    static let maxOutputBytes = 64 << 10
    static let pmset = URL(fileURLWithPath: "/usr/bin/pmset")
    static let launchctl = URL(fileURLWithPath: "/bin/launchctl")
    static let fdesetup = URL(fileURLWithPath: "/usr/bin/fdesetup")
    static let defaults = URL(fileURLWithPath: "/usr/bin/defaults")
    static let tailscaleCandidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]

    let runner: any ProcessRunning

    public init(runner: any ProcessRunning) {
        self.runner = runner
    }

    public func run() async -> [ReadinessItem] {
        let power = await output(Self.pmset, ["-g"]).map(Self.parsePowerSettings)
        return [
            Self.sleepItem(power?["sleep"]),
            Self.wakeItem(power?["womp"]),
            Self.autorestartItem(power?["autorestart"]),
            Self.remoteLoginItem(await output(Self.launchctl, ["print-disabled", "system"])),
            Self.tailscaleItem(await tailscaleVersion()),
            Self.autoLoginItem(await output(Self.defaults, ["read", "/Library/Preferences/com.apple.loginwindow", "autoLoginUser"])),
            Self.fileVaultItem(await output(Self.fdesetup, ["status"])),
        ]
    }

    /// Standard output of a successful run, cut to `maxOutputBytes`; nil on any failure.
    func output(_ executable: URL, _ arguments: [String]) async -> String? {
        guard let result = try? await runner.run(executable, arguments, stdin: nil), result.status == 0 else {
            return nil
        }
        return String(decoding: result.stdout.prefix(Self.maxOutputBytes), as: UTF8.self)
    }

    func tailscaleVersion() async -> String? {
        for candidate in Self.tailscaleCandidates {
            if let version = await output(URL(fileURLWithPath: candidate), ["version"]) {
                return version
            }
        }
        return nil
    }

    // MARK: Parsing

    /// `pmset -g`: "Currently in use:" lines of `name value`, where the name may have
    /// spaces ("Sleep On Power Button 1") and the value may be followed by a note
    /// ("sleep 1 (sleep prevented by …)"). Names are lowercased.
    static func parsePowerSettings(_ text: String) -> [String: Int] {
        let section = text.range(of: "Currently in use:").map { String(text[$0.upperBound...]) } ?? text
        var values: [String: Int] = [:]
        for line in section.split(separator: "\n").prefix(200) {
            let tokens = line.split(whereSeparator: \.isWhitespace)
            guard let index = tokens.firstIndex(where: { Int($0) != nil }), index > 0 else { continue }
            values[tokens[..<index].joined(separator: " ").lowercased()] = Int(tokens[index])
        }
        return values
    }

    /// `launchctl print-disabled system`: `"com.openssh.sshd" => enabled` (or `false`, in
    /// older releases) when Remote Login is on. sshd is disabled unless listed as enabled.
    static func isRemoteLoginOn(_ text: String) -> Bool {
        guard let line = text.split(separator: "\n").first(where: { $0.contains("\"com.openssh.sshd\"") }),
              let arrow = line.range(of: "=>")
        else { return false }
        let value = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        return value == "enabled" || value == "false"
    }

    /// The first line, trimmed and cut short, for showing a version.
    static func firstLine(_ text: String) -> String {
        String(text.split(separator: "\n").first?.trimmingCharacters(in: .whitespaces).prefix(40) ?? "")
    }

    // MARK: Items

    static let pmsetUnreadable = "Couldn’t read the power settings (pmset)."

    static func sleepItem(_ minutes: Int?) -> ReadinessItem {
        let fix = "sudo pmset -a sleep 0"
        guard let minutes else {
            return ReadinessItem(id: "sleep", title: "System sleep", state: .unknown, detail: pmsetUnreadable, fix: fix)
        }
        if minutes == 0 {
            return ReadinessItem(id: "sleep", title: "System sleep", state: .ok, detail: "The Studio never sleeps on its own.")
        }
        return ReadinessItem(
            id: "sleep", title: "System sleep", state: .warning,
            detail: "Sleeps after \(minutes) min idle. Sessions keep it awake while they run, but an idle Studio can drop off the network.",
            fix: fix)
    }

    static func wakeItem(_ value: Int?) -> ReadinessItem {
        let fix = "sudo pmset -a womp 1"
        switch value {
        case 1?:
            return ReadinessItem(id: "womp", title: "Wake for network access", state: .ok, detail: "An ssh connection wakes the Studio.")
        case nil:
            return ReadinessItem(id: "womp", title: "Wake for network access", state: .unknown, detail: pmsetUnreadable, fix: fix)
        default:
            return ReadinessItem(
                id: "womp", title: "Wake for network access", state: .warning,
                detail: "Off: a sleeping Studio ignores your ssh connection.", fix: fix)
        }
    }

    static func autorestartItem(_ value: Int?) -> ReadinessItem {
        let fix = "sudo pmset -a autorestart 1"
        switch value {
        case 1?:
            return ReadinessItem(id: "autorestart", title: "Restart after a power failure", state: .ok, detail: "The Studio turns itself back on.")
        case nil:
            return ReadinessItem(id: "autorestart", title: "Restart after a power failure", state: .unknown, detail: pmsetUnreadable, fix: fix)
        default:
            return ReadinessItem(
                id: "autorestart", title: "Restart after a power failure", state: .warning,
                detail: "Off: after a power cut the Studio stays off until someone presses the button.", fix: fix)
        }
    }

    static func remoteLoginItem(_ text: String?) -> ReadinessItem {
        let fix = "sudo systemsetup -setremotelogin on"
        guard let text else {
            return ReadinessItem(
                id: "remoteLogin", title: "Remote Login (ssh)", state: .unknown,
                detail: "Couldn’t read whether Remote Login is on.", fix: fix)
        }
        if isRemoteLoginOn(text) {
            return ReadinessItem(id: "remoteLogin", title: "Remote Login (ssh)", state: .ok, detail: "The MacBook can reach the host over ssh.")
        }
        return ReadinessItem(
            id: "remoteLogin", title: "Remote Login (ssh)", state: .warning,
            detail: "Off: the MacBook connects over ssh. Or turn it on in System Settings › General › Sharing.", fix: fix)
    }

    static func tailscaleItem(_ version: String?) -> ReadinessItem {
        guard let version else {
            return ReadinessItem(
                id: "tailscale", title: "Tailscale", state: .warning,
                detail: "Not found. Tailscale gives the MacBook a private route to the Studio from anywhere.",
                fix: "brew install --cask tailscale")
        }
        let shown = firstLine(version)
        return ReadinessItem(
            id: "tailscale", title: "Tailscale", state: .ok,
            detail: shown.isEmpty ? "Installed." : "Installed (\(shown)).")
    }

    static func autoLoginItem(_ user: String?) -> ReadinessItem {
        if let user, !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ReadinessItem(
                id: "autoLogin", title: "Automatic login", state: .ok,
                detail: "After a restart the Mac logs in by itself, so the host starts again.")
        }
        return ReadinessItem(
            id: "autoLogin", title: "Automatic login", state: .warning,
            detail: "After a restart the Mac waits at the login window and the host starts only once someone logs in. Set it in System Settings › Users & Groups (not available while FileVault is on).")
    }

    static func fileVaultItem(_ text: String?) -> ReadinessItem {
        let fix = "sudo fdesetup authrestart"
        guard let text else {
            return ReadinessItem(id: "fileVault", title: "FileVault", state: .unknown, detail: "Couldn’t read the FileVault status.")
        }
        if text.contains("FileVault is On") {
            return ReadinessItem(
                id: "fileVault", title: "FileVault", state: .warning,
                detail: "On: after a crash or power cut the Studio stops at the unlock screen and nothing starts, ssh included, until someone types the password. This is a trade-off, not a fault: FileVault protects the disk if the Mac is stolen. For a planned restart, unlock it once in advance:",
                fix: fix)
        }
        return ReadinessItem(id: "fileVault", title: "FileVault", state: .ok, detail: "Off: the Studio restarts by itself, with no unlock screen, which unattended restarts and automatic login need. The trade-off: its disk isn't encrypted if the Mac is stolen.")
    }

    /// One `pmset` command for every power setting that needs fixing, or nil.
    public static func combinedPowerFix(_ items: [ReadinessItem]) -> String? {
        let settings = [("sleep", "sleep 0"), ("womp", "womp 1"), ("autorestart", "autorestart 1")]
        let needed = settings.filter { id, _ in items.contains { $0.id == id && $0.state != .ok } }.map(\.1)
        return needed.count > 1 ? "sudo pmset -a " + needed.joined(separator: " ") : nil
    }
}
