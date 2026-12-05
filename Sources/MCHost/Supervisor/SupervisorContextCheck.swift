import Foundation
import MCProtocol

/// The host's second look at a context a client attached: the client built and bounded it,
/// but only what the host itself knows is trusted.
///
/// - A context from an area this host does not know is dropped.
/// - The session must be one the host runs; its project wins over the one the client named.
/// - The project must be one the host lists; only then may the supervisor read it.
/// - A decision the host knows and the rules flag as touching secrets is described by the
///   host's own tool and project only, whatever excerpt the client sent.
/// - Item and excerpt are cleaned again and the whole bounded to `SupervisorContext.maxBytes`.
/// - A doctor context keeps its area and a listed project named by its path, nothing else
///   (`doctor(_:projects:)`).
enum SupervisorContextCheck {
    struct Checked: Equatable {
        let context: SupervisorContext?
        /// The project the run may read, when the context names a known one.
        let project: ProjectInfo?
    }

    static func validate(
        _ raw: SupervisorContext?, projects: [ProjectInfo], sessions: [SessionInfo], decisions: [DecisionRecord]
    ) -> Checked {
        guard let raw, raw.area != .unknown else { return Checked(context: nil, project: nil) }
        if raw.area == .doctor { return doctor(raw, projects: projects) }
        let session = raw.sessionId.flatMap { id in sessions.first { $0.id == id } }
        let path = session?.projectPath ?? raw.projectPath
        let project = path.flatMap { path in projects.first { $0.path == path } }
        let decision = raw.decisionId.flatMap { id in decisions.first { $0.id == id } }
        var item = raw.item.map { SupervisorText.line($0, maxBytes: SupervisorContext.maxItemBytes) }
        var excerpt = SupervisorText.clean(raw.excerpt, maxBytes: SupervisorContext.maxBytes)
        if let decision, SupervisorContext.isSecretRelated(decision) {
            item = SupervisorText.line(
                SupervisorContext.shownHeadline(decision, sessions: sessions), maxBytes: SupervisorContext.maxItemBytes)
            excerpt = secretExcerpt(decision, sessions: sessions)
        }
        let context = SupervisorContext(
            area: raw.area, projectPath: project?.path, sessionId: session?.id, decisionId: decision?.id, item: item,
            excerpt: excerpt)
        return Checked(context: context, project: project)
    }

    /// The doctor is told nothing of the screen: the area, and the project the client named by
    /// its path when the host lists it. A session, decision, item or excerpt is dropped.
    static func doctor(_ raw: SupervisorContext, projects: [ProjectInfo]) -> Checked {
        let project = raw.projectPath.flatMap { path in projects.first { $0.path == path } }
        return Checked(context: SupervisorContext(area: .doctor, projectPath: project?.path, excerpt: ""), project: project)
    }

    /// What may be said about a decision that touches secrets: never its command, and a
    /// headline without the tool's input (`SupervisorContext.shownHeadline`).
    static func secretExcerpt(_ record: DecisionRecord, sessions: [SessionInfo]) -> String {
        [
            "Approval request (\(record.status.rawValue))",
            "Tool: " + SupervisorText.line(record.toolName, maxBytes: 80),
            "Headline: " + SupervisorText.line(SupervisorContext.shownHeadline(record, sessions: sessions), maxBytes: 400),
            "Rule: " + SupervisorText.line(record.ruleReason ?? "none", maxBytes: 200),
            "The command is withheld: it touches secrets.",
        ].joined(separator: "\n")
    }
}
