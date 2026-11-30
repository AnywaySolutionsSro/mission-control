import Foundation
import MCProtocol
@testable import MCUI

/// The Supervisor page with a host that serves the assistant and the memory list: two goals,
/// the global thread, the feed with a briefing, and notes of every kind and scope (A7).
@MainActor
enum SupervisorPageFixtures {
    typealias A = AssistantFixtures
    static let features: Set<HostFeature> = [.supervisorAssistant, .assistantEdits, .memoryView]
    static let otherProject = "/Users/me/code/website"

    static let briefing = SuggestionFixtures.item(
        .briefing, "daily", title: "Today's briefing", detail: "2 finished · 1 waits on you · next: SessionBrain")

    static var coldStart: GoalWithSteps {
        let goal = A.goal("Cut cold start under a second", id: Fixtures.id(902), follows: true, project: nil)
        return GoalWithSteps(goal: goal, steps: [
            A.step(6, goal: goal.id, title: "Measure the launch", workflow: .research, session: "s-9", derived: .running),
            A.step(7, goal: goal.id, title: "Lazy-load the catalogs"),
        ])
    }

    static func note(
        _ n: Int, _ text: String, kind: MemoryKind = .fact, project: String? = nil, reason: String? = nil, days: Double = 2
    ) -> SupervisorNote {
        SupervisorNote(
            id: Fixtures.id(980 + n), projectPath: project ?? "", text: text, createdAt: Fixtures.ago(days * 86_400), kind: kind,
            reason: reason, scope: project == nil ? .global : .project)
    }

    static let notes: [SupervisorNote] = [
        note(1, "Prefer small commits, one concern each", kind: .preference),
        note(2, "We chose in-stream MCP", kind: .decision, reason: "no socket is exposed", days: 30),
        note(3, "The Studio is the only host", days: 120),
        note(4, "Release notes go in docs/RELEASING.md", project: A.path),
        note(5, "The site deploys from main", kind: .decision, project: otherProject, reason: "one branch to watch", days: 95),
    ]

    /// The page shown (as ⌘4 shows it), with everything a view asks for already answered.
    static func page(features: Set<HostFeature> = features, notes: [SupervisorNote] = notes) -> (AppModel, SentMessages) {
        let model = Models.typical()
        model.apply(hostFeatures: features)
        model.apply(.supervisorBudget(ProjectFixtures.budget(.active)))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.show(.supervisor)
        model.apply(.supervisorThread(SupervisorPanelFixtures.thread))
        model.openBoard(projectPath: nil)
        model.apply(.boardState([A.plan, coldStart]))
        model.apply(.suggestions(items: [SuggestionFixtures.rg, briefing, SuggestionFixtures.env], more: 0, mutes: []))
        model.apply(.memoryNotes(notes: notes, more: 0))
        model.apply(.globalNotes(notes.filter { $0.projectPath.isEmpty }))
        return (model, sent)
    }

    /// What was sent, without the subscriptions the views make.
    static func requests(_ sent: SentMessages) -> [ClientMessage] {
        let quiet: [ClientMessage] = [.openBoard, .closeBoard, .openSupervisor, .closeSupervisor, .openMemory, .closeMemory]
        return sent.all.filter { !quiet.contains($0) }
    }
}
