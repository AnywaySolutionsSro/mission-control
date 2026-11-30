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

    /// Why a start of a proposal's brief is refused before it is claimed: it does not carry the
    /// brief (or the revision it names) as the host stored it (`SupervisorService.startMatches`). Nil for any other start,
    /// and for a brief the store does not hold or cannot read, which the claim then refuses.
    func briefStartMismatch(_ request: NewSession) -> String? {
        guard let origin = request.origin, let id = origin.proposalId, let supervisor,
              let brief = try? supervisor.storedBrief(id, index: origin.briefIndex ?? 0, revision: origin.revision) else { return nil }
        let matches = SupervisorService.startMatches(
            brief, prompt: request.prompt, mode: request.mode, isolation: request.isolation, agent: request.agent,
            model: request.model, effort: request.effort)
        return matches ? nil : SupervisorService.briefChanged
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
