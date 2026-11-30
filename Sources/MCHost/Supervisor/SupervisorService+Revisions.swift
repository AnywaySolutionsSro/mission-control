import Foundation
import MCProtocol

/// Briefs the user edits before starting them (spec §6.1, the start sheet). An edit is not a
/// start: the host checks the edited brief by the rules a proposed brief passes, stores it as
/// the brief's next revision (`ProposalStore.addRevision`) and answers with its draft. The
/// start then names that revision (`StartOrigin.revision`), and its presence proof and the
/// host's comparison (`HostEngine.briefStartMismatch`) are bound to that stored content.
extension SupervisorService {
    static let revisionKeepsStep = "an edited brief keeps its workflow and its step"
    static let tooManyRevisions = "that brief was edited too often; ask the Supervisor again"

    /// Checks and stores `revised` as the next revision of brief `index` of record `id`, and
    /// answers its draft. The record must be open, of a listed project, and the brief not
    /// started. A revision that fails the checks is refused; the record stays as it is.
    func reviseBrief(_ id: UUID, brief index: Int, _ revised: SessionBrief) async -> [ServerMessage] {
        let record: ProposalStore.Record
        switch openRecord(id) {
        case .failure(let refusal): return [.error(refusal.reason)]
        case .success(let found): record = found
        }
        guard let briefs = Self.briefs(of: record.proposal.action), briefs.indices.contains(index) else {
            return [.error(Self.unknownProposal)]
        }
        if let refusal = Self.revisionRefusal(of: briefs[index], revised) { return [.error(refusal)] }
        guard await project(record.thread) != nil else { return [.error(HostErrorText.unknownProject)] }
        let catalogs = await agentCatalogs()
        do {
            guard !(try proposals.starts(id)).contains(index) else { return [.error(Self.alreadyStarted)] }
            let facts = SessionBriefCheck.ProjectFacts(path: record.thread, board: try boardStore.board())
            if let refusal = SessionBriefCheck.recheck(revised, project: facts, catalogs: catalogs) { return [.error(refusal.reason)] }
            guard let number = try proposals.addRevision(id, brief: index, revised, at: clock()) else {
                return [.error(Self.tooManyRevisions)]
            }
            return [.newSessionDraft(
                projectPath: record.thread, prompt: revised.prompt, brief: revised,
                origin: StartOrigin(proposal: id, brief: index, revision: number))]
        } catch {
            log("supervisor: cannot store a brief's revision: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// Why `revised` may not replace `original`: it changes the workflow or the step, or names
    /// an effort with no model. (`SessionBrief` itself refuses another mode, an unknown agent
    /// and anything over its bounds.)
    static func revisionRefusal(of original: SessionBrief, _ revised: SessionBrief) -> String? {
        guard revised.workflow == original.workflow, revised.stepId == original.stepId else { return revisionKeepsStep }
        guard revised.effort == nil || revised.model != nil else { return SessionBriefCheck.effortNeedsModel }
        return nil
    }
}
