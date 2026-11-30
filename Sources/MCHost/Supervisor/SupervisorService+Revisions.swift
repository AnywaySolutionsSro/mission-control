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

    static let revisionKeepsAgent = "an edited brief keeps its agent, model and effort"
    static let revisionKeepsOpening = "an edited brief keeps the command its prompt opens with"
    static let revisionHidden = "the edited text holds characters that would not be shown; type it again"

    /// Why `revised` may not replace `original`, by the rules a proposed brief passes: it keeps
    /// the workflow, step, agent, model and effort; its title is one clean line; its prompt is
    /// clean text (unchanged by `SupervisorText.clean` and by the cards' sanitizer, trimmed) that keeps the command it
    /// opened with, if any, and otherwise starts with no `/` and no combining mark.
    static func revisionRefusal(of original: SessionBrief, _ revised: SessionBrief) -> String? {
        guard revised.workflow == original.workflow, revised.stepId == original.stepId else { return revisionKeepsStep }
        guard revised.agent == original.agent, revised.model == original.model, revised.effort == original.effort else {
            return revisionKeepsAgent
        }
        let title = TextSanitizer.plainResult(revised.title, maxLength: revised.title.utf8.count + 1)
        guard SupervisorText.line(revised.title, maxBytes: BoardLimits.briefTitleBytes) == revised.title, !title.capped,
              title.text == revised.title else { return revisionHidden }
        return promptRefusal(revised.prompt, original: original)
    }

    /// The prompt's checks: the original's command (and the space after it) kept, then a body
    /// as clean as a proposed prompt.
    static func promptRefusal(_ prompt: String, original: SessionBrief) -> String? {
        var body = Substring(prompt)
        if original.prompt.hasPrefix("/") {
            let command = String(original.prompt.prefix { $0 != " " }) + " "
            guard prompt.hasPrefix(command) else { return revisionKeepsOpening }
            body = body.dropFirst(command.count)
        }
        let text = String(body)
        let clean = SupervisorText.clean(text, maxBytes: BoardLimits.promptBytes).trimmingCharacters(in: .whitespacesAndNewlines)
        // Also unchanged by the display sanitizer a card uses, so the client could show it whole.
        let shown = TextSanitizer.multilineResult(text, maxBytes: text.utf8.count + 1)
        guard clean.utf8.elementsEqual(text.utf8), !shown.capped, shown.text.utf8.elementsEqual(text.utf8) else { return revisionHidden }
        guard let first = text.unicodeScalars.first else { return SessionBriefCheck.noPrompt }
        guard first != "/" else { return SessionBriefCheck.leadingCommand }
        guard first.properties.generalCategory != .nonspacingMark else { return SessionBriefCheck.leadingMark }
        return nil
    }
}
