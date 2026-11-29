import Foundation
import MCProtocol

/// A brief checked again when the user acts on it (`SupervisorService.actOnProposal`) and when
/// its session starts. The brief passed `check` when the model proposed it; since then the
/// agent's catalog may have changed and the step may have been started, marked or removed.
extension SessionBriefCheck {
    static let commandGone = "the workflow's command is no longer in the agent's catalog"
    /// The host holds no catalog of the agent now (none of its sessions is listed): the
    /// brief is neither confirmed nor out of date.
    static let catalogUnknown = "the agent's catalog is not known now; open one of its sessions and try again"

    /// Nil when the brief still holds, else why not:
    /// - `catalogUnknown` for a brief that names a model or opens with a command while the
    ///   host holds no catalog of its agent;
    /// - a model the named agent's catalog no longer lists, or an effort that model no longer offers;
    /// - a prompt that opens with a command other than the one the workflow's opening would
    ///   now be (`DelegationTemplates.opening`): the command left the catalog;
    /// - a step that is no longer free (`freeStep`).
    /// A brief's own prompt never starts with "/" (`check` refuses that), so a leading "/" is
    /// always the opening the host gave it.
    static func recheck(
        _ brief: SessionBrief, project: ProjectFacts, catalogs: [AgentKind: AgentCatalogFacts]
    ) -> ToolRefusal? {
        do throws(ToolRefusal) {
            if brief.model != nil || brief.prompt.hasPrefix("/") {
                guard let agent = brief.agent, let catalog = catalogs[agent] else { throw ToolRefusal(catalogUnknown) }
                try checkCatalog(brief, agent: agent, catalog)
            }
            if let stepId = brief.stepId { _ = try freeStep(stepId, in: project) }
            return nil
        } catch {
            return error
        }
    }

    /// The brief's model and effort are in the catalog, and its command (if it opens with one)
    /// is the one its workflow's opening would be now.
    private static func checkCatalog(_ brief: SessionBrief, agent: AgentKind, _ catalog: AgentCatalogFacts) throws(ToolRefusal) {
        if let raw = brief.model {
            guard let model = catalog.models.first(where: { $0.id == raw }) else { throw ToolRefusal(unknownModel) }
            if let effort = brief.effort, !model.efforts.contains(effort) { throw ToolRefusal(unknownEffort) }
        }
        guard brief.prompt.hasPrefix("/") else { return }
        let command = String(brief.prompt.prefix { $0 != " " })
        let opening = DelegationTemplates.opening(brief.workflow, agent: agent, catalog: catalog.commands)
        guard opening == .command(command) else { throw ToolRefusal(commandGone) }
    }
}
