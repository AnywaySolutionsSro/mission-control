import Foundation
import MCProtocol

/// What the host log records of the event flow (W4-LIVE): who is subscribed. Only kinds and
/// counts: never a payload, a prompt or a path a client sent.
extension HostEngine {
    func logClient(connected: Bool, remote: Bool) {
        let kind = remote ? "a remote client" : "a local client"
        log("host: \(kind) \(connected ? "subscribed" : "left"); \(subscriberCount) subscribed")
    }
}
