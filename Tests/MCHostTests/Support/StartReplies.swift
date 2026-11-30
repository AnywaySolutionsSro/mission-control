import Foundation
import MCProtocol
@testable import MCHost

/// How a start or a resume is answered (CDX1): `sessionStarted`, or a failure with a reason.
extension Array where Element == ServerMessage {
    /// One `sessionStarted`: the agent started.
    var isStarted: Bool {
        guard count == 1, case .sessionStarted = self[0] else { return false }
        return true
    }

    /// One failure of a start that began: code `failed`, a reason, and words that begin with `prefix`.
    func isStartFailure(_ prefix: String = HostEngine.startFailed) -> Bool {
        guard count == 1, case .failure(let error) = self[0] else { return false }
        return error.code == .failed && error.reason != nil && error.message.hasPrefix(prefix)
    }
}
