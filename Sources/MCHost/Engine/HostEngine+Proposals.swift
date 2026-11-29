import Foundation
import MCProtocol

/// A session started from a supervisor proposal (W4-FIX): refused when that proposal
/// already started one, recorded once it runs.
extension HostEngine {
    /// Why a start from `origin` is refused, or nil (no origin, or no supervisor to ask).
    func proposalRefusal(_ origin: StartOrigin?, projectPath: String) async -> String? {
        guard let origin, let supervisor else { return nil }
        return await supervisor.startRefusal(origin, projectPath: projectPath)
    }

    /// The start from `origin` failed before any agent started: its claim is given back.
    func releaseProposalStart(_ origin: StartOrigin?) async {
        guard let origin, let supervisor else { return }
        await supervisor.releaseStart(origin)
    }

    /// The start from `origin` failed after its agent may have started: its claim stays.
    func abandonProposalStart(_ origin: StartOrigin?) async {
        guard let origin, let supervisor else { return }
        await supervisor.abandonStart(origin)
    }

    func recordProposalStart(_ origin: StartOrigin?, sessionId: String, projectPath: String) async {
        guard let origin, let supervisor else { return }
        await supervisor.recordStart(origin, sessionId: sessionId, projectPath: projectPath)
    }
}
