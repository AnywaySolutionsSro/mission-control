import Foundation
import MCProtocol

/// A session started from a supervisor proposal (W4-FIX): refused when that proposal
/// already started one, recorded once it runs.
extension HostEngine {
    /// Why a start from `origin` is refused, or nil (no origin, or no supervisor to ask).
    func proposalRefusal(_ origin: StartOrigin?, projectPath: String, grant: UUID? = nil) async -> String? {
        guard let origin, let supervisor else { return nil }
        return await supervisor.startRefusal(origin, projectPath: projectPath, grant: grant)
    }

    /// The content a start of a proposal's brief carries, as the host stored it: the brief (or
    /// the revision it names), and for a batch the ticked rows' briefs in the signed order.
    struct StoredBriefStart: Sendable {
        let brief: SessionBrief
        let batch: (rows: [Int], briefs: [SessionBrief])?
    }

    static let noSupervisor = "supervisor not available"
    static let badBatch = "that batch does not match its proposal; start it from its card"

    /// The stored content `origin` names, or why there is none. It fails closed: no supervisor,
    /// an unknown record, row or revision, a store that cannot be read, or a batch that names a
    /// revision, repeats a row, leaves out the start's own row or holds more than
    /// `BoardLimits.batch` rows is a refusal, never an empty statement.
    func storedBriefStart(_ origin: StartOrigin) -> Result<StoredBriefStart, ToolRefusal> {
        guard let id = origin.proposalId else { return .failure(ToolRefusal(SupervisorService.unknownProposal)) }
        guard let supervisor else { return .failure(ToolRefusal(Self.noSupervisor)) }
        let index = origin.briefIndex ?? 0
        do {
            guard let rows = origin.batch else {
                guard let brief = try supervisor.storedBrief(id, index: index, revision: origin.revision) else {
                    return .failure(ToolRefusal(SupervisorService.unknownProposal))
                }
                return .success(StoredBriefStart(brief: brief, batch: nil))
            }
            guard origin.revision == nil, (1...BoardLimits.batch).contains(rows.count), Set(rows).count == rows.count,
                  rows.contains(index) else { return .failure(ToolRefusal(Self.badBatch)) }
            var briefs: [SessionBrief] = []
            for row in rows {
                guard let brief = try supervisor.storedBrief(id, index: row) else { return .failure(ToolRefusal(Self.badBatch)) }
                briefs.append(brief)
            }
            guard let own = zip(rows, briefs).first(where: { $0.0 == index })?.1 else { return .failure(ToolRefusal(Self.badBatch)) }
            return .success(StoredBriefStart(brief: own, batch: (rows, briefs)))
        } catch {
            log("host: cannot read a brief's stored content: \(error)")
            return .failure(ToolRefusal(HostErrorText.storeFailure))
        }
    }

    /// Why a start of a proposal's brief is refused before it is claimed: its stored content
    /// cannot be found (`storedBriefStart`), or it does not carry the brief (or the revision it
    /// names) as stored (`SupervisorService.startMatches`). Nil for a start of no proposal.
    func briefStartMismatch(_ request: NewSession) -> String? {
        guard let origin = request.origin, origin.proposalId != nil else { return nil }
        switch storedBriefStart(origin) {
        case .failure(let refusal):
            return refusal.reason
        case .success(let stored):
            let matches = SupervisorService.startMatches(
                stored.brief, prompt: request.prompt, mode: request.mode, isolation: request.isolation, agent: request.agent,
                model: request.model, effort: request.effort)
            return matches ? nil : SupervisorService.briefChanged
        }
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
