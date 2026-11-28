import Foundation
import MCProtocol

/// What the app's key may forward on the Studio (for viewing a session's local web server).
///
/// OpenSSH's `permitopen` takes one literal `host:port`, or `*` for every port: there are
/// no port ranges (sshd(8), AUTHORIZED_KEYS FILE FORMAT; checked against OpenSSH 10.5).
/// So "ports 1024–65535 only" cannot be written. The choices are no forwarding at all (the
/// default), a list of exact loopback ports, or every loopback port, which also reaches
/// whatever else listens on the Studio's loopback (databases, admin pages). Forwarding is
/// never allowed to another machine. `port-forwarding` also re-enables remote (`-R`)
/// forwarding, and `permitlisten` has no "none" (sshd rejects the whole line), so it is
/// pinned to the one loopback port in `deadListen`.
public enum ForwardingAccess: Equatable, Sendable {
    case none
    /// Only these loopback ports (each becomes its own `permitopen`).
    case ports([UInt16])
    /// Every loopback port: `permitopen="127.0.0.1:*"` and `permitopen="[::1]:*"`.
    case anyLoopbackPort
}

/// One `authorized_keys` line for the app's key, on the Studio:
///
///     restrict,pty,command="'<relay>' --socket '<socket>' --key SHA256:…",from="100.64.0.0/10,…" ssh-ed25519 AAAA… ai-mission-control
///
/// - `restrict` turns off port, agent and X11 forwarding, `~/.ssh/rc`, PTYs, and anything
///   OpenSSH restricts in future.
/// - `command=` runs `mc-relay` whatever the client asked for. The relay bridges the
///   control socket or attaches to one of the app's tmux sessions, and refuses the rest.
/// - `pty` (optional) gives back the terminal the live session view needs.
/// - `from=` names the networks the key works from.
///
/// Every field is validated to a closed alphabet before it is placed, so no input can end
/// a quoted option early, add an option, or start a second line.
public struct AuthorizedKeyLine: Equatable, Sendable {
    /// Tailscale's address ranges: CGNAT IPv4 and its IPv6 ULA prefix.
    public static let tailscaleSources = ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]
    public static let comment = "ai-mission-control"
    static let maxSources = 16
    static let maxSourceLength = 64
    static let maxPorts = 32
    /// The only place the key may listen with `-R` once forwarding is on: the loopback
    /// "discard" port, which nothing connects to. Every other listen request is refused.
    static let deadListen = "127.0.0.1:9"
    private static let sourceScalars = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.:/*?-".unicodeScalars
    )

    public let key: SSHPublicKey
    /// The installed `mc-relay` on the Studio.
    public let relayPath: String
    /// The host's control socket on the Studio.
    public let socketPath: String
    /// `from=` patterns; empty leaves the key usable from anywhere.
    public let sources: [String]
    /// Whether the live terminal view may attach (adds `pty`).
    public let allowsTerminal: Bool
    public let forwarding: ForwardingAccess
    /// The laptop's presence key (`PresenceKeyText`), passed to `mc-relay --presence`: the
    /// host then wants a Touch ID proof from this key for sensitive requests (W4-SEC2).
    public let presenceKey: String?

    public init(
        key: SSHPublicKey,
        relayPath: String,
        socketPath: String,
        sources: [String] = AuthorizedKeyLine.tailscaleSources,
        allowsTerminal: Bool = true,
        forwarding: ForwardingAccess = .none,
        presenceKey: String? = nil
    ) throws(AccessError) {
        for path in [relayPath, socketPath] {
            guard path.hasPrefix("/"), ShellQuote.isSafeRemoteArgument(path) else {
                throw .invalid("Paths on the Studio must be absolute and plain: no quotes, “$”, “~” or backslashes.")
            }
        }
        guard sources.count <= Self.maxSources, sources.allSatisfy(Self.isValidSource) else {
            throw .invalid("Allowed networks must be addresses, CIDR ranges or host patterns, separated by commas.")
        }
        if case .ports(let ports) = forwarding {
            guard !ports.isEmpty, ports.count <= Self.maxPorts, !ports.contains(0) else {
                throw .invalid("Forwarded ports must be 1–65535, at most \(Self.maxPorts) of them.")
            }
        }
        if let presenceKey, PresenceKeyText.decode(presenceKey) == nil {
            throw .invalid("The approval key is not valid. Make the app’s key again.")
        }
        self.presenceKey = presenceKey
        self.key = key
        self.relayPath = relayPath
        self.socketPath = socketPath
        self.sources = sources
        self.allowsTerminal = allowsTerminal
        self.forwarding = forwarding
    }

    /// The relay and socket of the Studio account `user`, where the host installs them.
    public static func standardPaths(user: String) -> (relay: String, socket: String) {
        let root = "/Users/\(user)/Library/Application Support/MissionControl"
        return (root + "/bin/mc-relay", root + "/control.sock")
    }

    /// Splits what the user typed ("100.64.0.0/10, 192.168.1.0/24") into patterns.
    public static func sources(from text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    /// One `from=` pattern: an address, CIDR range or host pattern. No `!` negation (a
    /// list of only negations matches nothing and reads as if it allowed), quotes or commas.
    static func isValidSource(_ source: String) -> Bool {
        (1...maxSourceLength).contains(source.utf8.count) && source.unicodeScalars.allSatisfy(sourceScalars.contains)
    }

    /// The forced command, as the Studio's login shell runs it. The paths passed
    /// `ShellQuote.isSafeRemoteArgument`, so single quotes hold them in every common shell,
    /// and the result has no `"` or `\` to escape inside the `command="…"` option.
    public var command: String {
        ShellQuote.quote(relayPath) + " --socket " + ShellQuote.quote(socketPath) + " --key " + key.fingerprint
            + (presenceKey.map { " --presence " + $0 } ?? "")
    }

    public var options: [String] {
        var options = ["restrict"]
        if allowsTerminal { options.append("pty") }
        switch forwarding {
        case .none:
            break
        case .ports(let ports):
            options.append("port-forwarding")
            options += ports.map { "permitopen=\"127.0.0.1:\($0)\"" }
            options.append("permitlisten=\"\(Self.deadListen)\"")
        case .anyLoopbackPort:
            options += ["port-forwarding", "permitopen=\"127.0.0.1:*\"", "permitopen=\"[::1]:*\""]
            options.append("permitlisten=\"\(Self.deadListen)\"")
        }
        options.append("command=\"\(command)\"")
        if !sources.isEmpty { options.append("from=\"\(sources.joined(separator: ","))\"") }
        return options
    }

    /// The whole line, without a trailing newline.
    public var text: String {
        options.joined(separator: ",") + " " + key.text + " " + Self.comment
    }

    /// One command for the Studio's Terminal that appends the line (creating `~/.ssh` and
    /// the file private if they are missing).
    public var appendCommand: String {
        "umask 077; mkdir -p ~/.ssh && printf '%s\\n' " + ShellQuote.quote(text) + " >> ~/.ssh/authorized_keys"
    }
}
