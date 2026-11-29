import CryptoKit
import Foundation

/// Proof that a person was at the laptop when a sensitive request was made (W4-SEC2).
///
/// The laptop holds a P-256 key in its Secure Enclave that signs only after Touch ID or the
/// account password (`.userPresence`). Its public half is written into the Studio's
/// `authorized_keys` line next to the app's SSH key (`mc-relay --presence …`), so only
/// someone who could already edit that file can enroll one. The host then refuses, from a
/// connection that came in with such a line, an approval of a dangerous request, a session
/// that edits or runs without asking, and trusting a folder, unless the message carries a
/// fresh signature over exactly that request. A copied SSH key, or a process riding the
/// laptop's connection, cannot make one.
public struct PresenceProof: Codable, Sendable, Hashable {
    /// When the laptop signed, by its clock (the host allows a little skew).
    public let signedAt: Date
    /// The DER-encoded ECDSA P-256 signature over `PresenceStatement.message(signedAt:)`.
    public let signature: Data

    public init(signedAt: Date, signature: Data) {
        self.signedAt = signedAt
        self.signature = signature
    }
}

/// What a proof is about, so a proof for one request never fits another.
public enum PresenceStatement: Equatable, Sendable {
    /// Approving decision `id`, whose detail hashes to `detailHash` (lowercase SHA-256 hex).
    case approve(id: UUID, detailHash: String)
    /// Starting (or resuming) a session in `projectPath` in a mode that does not ask.
    case start(projectPath: String, mode: PermissionMode)
    /// Answering a session's "trust this folder?" with yes.
    case trust(sessionId: String)
    /// Adding a project source (W4-ROOTS): what sessions and the supervisor may reach widens.
    /// `kind` nil is "detect it", `depth` as asked (nil is 1).
    case addSource(path: String, kind: ProjectSourceKind?, depth: Int)
    /// Removing a project source.
    case removeSource(path: String)
    /// Handing session `sessionId` to its agent's own TUI in a terminal ("Open in terminal"),
    /// interrupting its running turn or not: a proof for one never fits the other.
    case openInTerminal(sessionId: String, interrupt: Bool)
    /// Running `command` on session `sessionId` (`ClientMessage.runCommand`), for a command
    /// that needs presence (`SessionCommand.needsPresence`). Bound to the whole command, its
    /// arguments too.
    case command(sessionId: String, command: SessionCommand)
    /// Switching session `sessionId` to `mode`, when that lets its agent do more than before.
    case mode(sessionId: String, mode: PermissionMode)

    static let version = "mc-presence-1"

    /// The approve statement for a decision record: bound to its id, its whole detail and
    /// its notes. Each note follows the detail after a NUL (a byte neither is shown with), as
    /// in the phone's command hash, so a detail with notes never signs like one without.
    public static func approve(_ record: DecisionRecord) -> PresenceStatement {
        .approve(id: record.id, detailHash: hash(record.notes.reduce(record.detail) { $0 + "\u{0}" + $1 }))
    }

    /// The exact bytes signed: one line, fields separated by `|`, the free-text field hashed.
    public func message(signedAt: Date) -> Data {
        let seconds = String(Int64(signedAt.timeIntervalSince1970.rounded(.down)))
        let fields: [String] = switch self {
        case .approve(let id, let detailHash): ["approve", id.uuidString.lowercased(), detailHash]
        case .start(let projectPath, let mode): ["start", mode.rawValue, Self.hash(projectPath)]
        case .trust(let sessionId): ["trust", Self.hash(sessionId)]
        case .addSource(let path, let kind, let depth):
            ["source-add", kind?.rawValue ?? "auto", String(depth), Self.hash(path)]
        case .removeSource(let path): ["source-remove", Self.hash(path)]
        case .openInTerminal(let sessionId, let interrupt):
            ["terminal", interrupt ? "interrupt" : "no-interrupt", Self.hash(sessionId)]
        case .command(let sessionId, let command):
            ["command", command.name.rawValue, Self.hash(sessionId), Self.hash(Self.canonical(command))]
        case .mode(let sessionId, let mode): ["mode", mode.rawValue, Self.hash(sessionId)]
        }
        return Data(([Self.version] + fields + [seconds]).joined(separator: "|").utf8)
    }

    /// The command as JSON with sorted keys: the same bytes on both sides for the same command.
    static func canonical(_ command: SessionCommand) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(command)).map { String(decoding: $0, as: UTF8.self) } ?? command.name.rawValue
    }

    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension PermissionMode {
    /// How much the agent may do without asking, from plan (reads only) to bypass (asks
    /// nothing). A switch to a mode of greater breadth widens what the agent may do.
    public var breadth: Int {
        switch self {
        case .plan: 0
        case .rules: 1
        case .acceptEdits: 2
        case .bypass: 3
        }
    }

    /// True when `self` lets the agent do less without asking than `other`.
    public func isNarrower(than other: PermissionMode) -> Bool {
        breadth < other.breadth
    }
}

/// The public half of a laptop's presence key as it travels: the 64-byte raw P-256 point,
/// base64url without padding (86 characters from `[A-Za-z0-9_-]`, safe on a command line).
public enum PresenceKeyText {
    public static let length = 86
    private static let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".unicodeScalars)

    public static func encode(_ raw: Data) -> String {
        raw.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The raw key, or nil unless `text` is exactly a well-formed key.
    public static func decode(_ text: String) -> Data? {
        guard text.unicodeScalars.count == length, text.unicodeScalars.allSatisfy(alphabet.contains) else { return nil }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
        guard let raw = Data(base64Encoded: standard), (try? P256.Signing.PublicKey(x963Representation: Data([4]) + raw)) != nil else {
            return nil
        }
        return raw
    }
}
