import Foundation
import MCProtocol

/// What the `authorized_keys` line tells `mc-relay`: its own arguments, which the client
/// cannot change.
public struct RelayConfig: Equatable, Sendable {
    /// The host's control socket.
    public let socketPath: String
    /// The fingerprint of the key this line is for, reported to the host.
    public let keyFingerprint: String?
    /// The laptop's presence key (`PresenceKeyText`), reported to the host (W4-SEC2).
    public let presenceKey: String?

    /// Parses `--socket <absolute path> [--key SHA256:…] [--presence <key>]`. Anything else
    /// is refused.
    public init?(arguments: [String]) {
        var socket: String?
        var key: String?
        var presence: String?
        var rest = ArraySlice(arguments)
        while let flag = rest.popFirst() {
            guard let value = rest.popFirst() else { return nil }
            switch flag {
            case "--socket" where socket == nil: socket = value
            case "--key" where key == nil: key = value
            case "--presence" where presence == nil: presence = value
            default: return nil
            }
        }
        guard let socket, socket.hasPrefix("/") else { return nil }
        if key != nil, ClientDevice.fingerprint(from: key) == nil { return nil }
        if let presence, PresenceKeyText.decode(presence) == nil { return nil }
        socketPath = socket
        keyFingerprint = key
        presenceKey = presence
    }
}

/// What the client asked sshd to run (`SSH_ORIGINAL_COMMAND`), reduced to the two things
/// the app's key may do. The text is only ever compared, never executed or passed to a shell.
public enum RelayRequest: Equatable, Sendable {
    /// Bridge stdin and stdout to the control socket.
    case control
    /// Attach to the app's tmux session with exactly this name.
    case attach(session: String)
    /// Carry one TCP connection to this Studio port, once the host allows it (P2).
    case forward(port: Int)
    case refused

    public static let tmuxServer = "mission-control"
    static let maxNameLength = 64
    /// What the app sends for the control channel; the socket path after it is ignored,
    /// since the relay only ever opens its own.
    static let controlPrefix = "nc -U "
    /// What the app's live view sends, around the session name.
    static let attachPrefixes = [
        "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH tmux -L \(tmuxServer) attach -t '=",
        "tmux -L \(tmuxServer) attach -t '=",
    ]
    static let attachSuffix = "'"
    /// What the laptop's `RelayPortForwarder` sends, before the port number.
    static let forwardPrefix = "forward "
    static let maxPortDigits = 5
    private static let nameScalars = Set("abcdefghijklmnopqrstuvwxyz0123456789-".unicodeScalars)

    /// No command, or the app's `nc -U <socket>`, is the control channel. The app's exact
    /// attach command with a session name of `[a-z0-9-]{1,64}` is the terminal. Everything
    /// else (another program, extra words, shell syntax, another tmux command) is refused.
    /// `forward <port>` with a plain decimal port in `SessionPort.range` is a forward.
    public static func classify(originalCommand: String?) -> RelayRequest {
        guard let command = originalCommand, !command.isEmpty else { return .control }
        if command.hasPrefix(forwardPrefix) {
            return forwardPort(command.dropFirst(forwardPrefix.count)).map { .forward(port: $0) } ?? .refused
        }
        if command.hasPrefix(controlPrefix), isPlainSocketArgument(command.dropFirst(controlPrefix.count)) {
            return .control
        }
        for prefix in attachPrefixes where command.hasPrefix(prefix) && command.hasSuffix(attachSuffix) {
            let name = String(command.dropFirst(prefix.count).dropLast(attachSuffix.count))
            return isValidSessionName(name) ? .attach(session: name) : .refused
        }
        return .refused
    }

    /// One optionally single-quoted argument drawn from `ShellQuote`'s safe alphabet.
    static func isPlainSocketArgument(_ argument: Substring) -> Bool {
        var path = argument
        if path.hasPrefix("'"), path.hasSuffix("'"), path.count >= 2 {
            path = path.dropFirst().dropLast()
        }
        return ShellQuote.isSafeRemoteArgument(String(path))
    }

    /// 1–5 ASCII digits without a leading zero, in `SessionPort.range`; nothing else (no
    /// sign, space, second word or other numerals).
    static func forwardPort(_ text: Substring) -> Int? {
        let digits = text.unicodeScalars
        guard (1...maxPortDigits).contains(digits.count), digits.first != "0",
              digits.allSatisfy({ ("0"..."9").contains($0) }),
              let port = Int(text), SessionPort.isValid(port: port)
        else { return nil }
        return port
    }

    static func isValidSessionName(_ name: String) -> Bool {
        (1...maxNameLength).contains(name.unicodeScalars.count) && name.unicodeScalars.allSatisfy(nameScalars.contains)
    }
}
