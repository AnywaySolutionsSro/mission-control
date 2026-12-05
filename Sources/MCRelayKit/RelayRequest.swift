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

/// What the client asked sshd to run (`SSH_ORIGINAL_COMMAND`), reduced to the three things
/// the app's key may do (the control channel, a proven attach, a port forward), or a refusal.
/// The text is only ever compared, never executed or passed to a shell.
public enum RelayRequest: Equatable, Sendable {
    /// Bridge stdin and stdout to the control socket.
    case control
    /// Attach to the app's tmux window with exactly this name, once the host has checked
    /// `proof` (`PresenceStatement.attach`) and that it opened the window itself (SEC1 I1).
    case attach(session: String, proof: PresenceProof)
    /// Carry one TCP connection to this Studio port, once the host allows it (P2).
    case forward(port: Int)
    /// The tmux attach an Octopod from before SEC1 sends: refused, with a message that says
    /// to update Octopod on the laptop.
    case legacyAttach
    case refused

    public static let tmuxServer = "mission-control"
    static let maxNameLength = 64
    /// What the app sends for the control channel; the socket path after it is ignored,
    /// since the relay only ever opens its own.
    static let controlPrefix = "nc -U "
    /// What the app's live view sends: `attach <window> <unix seconds> <signature>`, the
    /// signature DER in base64url without padding. A plain `tmux attach` is refused: the key
    /// alone never reaches a terminal.
    static let attachPrefix = PresenceProof.attachPrefix
    static let maxSecondsDigits = 12
    static let maxSignatureCharacters = 128
    private static let signatureScalars = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".unicodeScalars)
    /// What an Octopod from before SEC1 sends to attach, without a proof.
    static let legacyAttachPrefixes = [
        "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH tmux -L \(tmuxServer) attach -t '=",
        "tmux -L \(tmuxServer) attach -t '=",
    ]
    /// What the laptop's `RelayPortForwarder` sends, before the port number.
    static let forwardPrefix = "forward "
    static let maxPortDigits = 5
    private static let nameScalars = Set("abcdefghijklmnopqrstuvwxyz0123456789-".unicodeScalars)

    /// No command, or the app's `nc -U <socket>`, is the control channel. `attach <window>
    /// <seconds> <signature>`, with a window name of `[a-z0-9-]{1,64}`, is the terminal (the
    /// host still checks the proof). An older app's exact tmux attach command is
    /// `legacyAttach`. Everything else (another program, extra words, shell syntax, another
    /// tmux command) is refused. `forward <port>` with a plain decimal port in
    /// `SessionPort.range` is a forward.
    public static func classify(originalCommand: String?) -> RelayRequest {
        guard let command = originalCommand, !command.isEmpty else { return .control }
        if command.hasPrefix(forwardPrefix) {
            return forwardPort(command.dropFirst(forwardPrefix.count)).map { .forward(port: $0) } ?? .refused
        }
        if command.hasPrefix(controlPrefix), isPlainSocketArgument(command.dropFirst(controlPrefix.count)) {
            return .control
        }
        if command.hasPrefix(attachPrefix) {
            return attach(command.dropFirst(attachPrefix.count))
        }
        for prefix in legacyAttachPrefixes where command.hasPrefix(prefix) && command.hasSuffix("'") {
            let name = String(command.dropFirst(prefix.count).dropLast())
            return isValidSessionName(name) ? .legacyAttach : .refused
        }
        return .refused
    }

    /// `<window> <seconds> <signature>`: exactly three words, each from its own closed alphabet.
    static func attach(_ text: Substring) -> RelayRequest {
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 3, isValidSessionName(String(words[0])),
              (1...maxSecondsDigits).contains(words[1].count), words[1].unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
              let seconds = Int64(words[1]),
              (1...maxSignatureCharacters).contains(words[2].count), words[2].unicodeScalars.allSatisfy(signatureScalars.contains),
              let signature = signatureData(String(words[2]))
        else { return .refused }
        let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: TimeInterval(seconds)), signature: signature)
        return .attach(session: String(words[0]), proof: proof)
    }

    static func signatureData(_ text: String) -> Data? {
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4))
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
