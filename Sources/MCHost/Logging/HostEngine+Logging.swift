import Foundation
import MCProtocol

/// What the host log records of the event flow (W4-LIVE): which hooks arrive and who is
/// subscribed. Only kinds, ids and counts: never a payload, a prompt or a path a client sent.
extension HostEngine {
    /// The status line runs every few seconds per session: it would drown everything else.
    static let unloggedHooks: Set<HookKind> = [.statusLine]

    /// Session ids are logged only in their own shape: any process of this user can write
    /// to the hook socket, and the log is no place for what it sends.
    static let maxLoggedIdBytes = 64

    func logHook(_ envelope: HookEnvelope) {
        guard !Self.unloggedHooks.contains(envelope.kind) else { return }
        log("host: hook \(envelope.kind.rawValue) from session \(Self.loggable(envelope.sessionId))")
    }

    static func loggable(_ sessionId: String) -> String {
        let shaped = sessionId.utf8.count <= maxLoggedIdBytes
            && sessionId.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-") }
        return shaped ? sessionId : "(unrecognised id)"
    }

    func logClient(connected: Bool, remote: Bool) {
        let kind = remote ? "a remote client" : "a local client"
        log("host: \(kind) \(connected ? "subscribed" : "left"); \(subscriberCount) subscribed")
    }
}
