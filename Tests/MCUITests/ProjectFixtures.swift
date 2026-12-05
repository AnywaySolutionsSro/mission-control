import Foundation
import MCProtocol
@testable import MCUI

/// Supervisor data for the project page's tests.
enum ProjectFixtures {
    static let path = "/Users/me/code/mission-control"
    static let other = "/Users/me/code/atelier"

    static func idea(
        _ n: Int,
        kind: SupervisorIdea.Kind = .idea,
        title: String,
        rationale: String = "Because it helps.",
        prompt: String? = "Do the thing carefully",
        businessLogic: Bool = false,
        status: SupervisorIdea.Status = .new,
        age: TimeInterval = 600,
        project: String = path
    ) -> SupervisorIdea {
        SupervisorIdea(
            id: Fixtures.id(100 + n), projectPath: project, kind: kind, title: title, rationale: rationale,
            proposedPrompt: prompt, businessLogic: businessLogic, status: status, createdAt: Fixtures.ago(age)
        )
    }

    static func message(
        _ n: Int, _ role: ThreadMessage.Role, _ body: String, age: TimeInterval = 300, idea: UUID? = nil,
        project: String = path
    ) -> ThreadMessage {
        ThreadMessage(id: Fixtures.id(200 + n), projectPath: project, role: role, body: body, at: Fixtures.ago(age), ideaId: idea)
    }

    static let summary = ProjectSummary(
        projectPath: path,
        generatedAt: Fixtures.ago(3_600),
        headSha: "f9fe7214c0ffee",
        body: """
        **Octopod** is a native macOS app that supervises Claude Code and Codex sessions.

        Recent work:
          - Flat layers replaced Liquid Glass across the window (b07ee40).
          - The supervisor contract landed, not served yet (f9fe721).

        Risks: the project page has no host side yet. See [the spec](https://example.com).
        """
    )

    static let ideas: [SupervisorIdea] = [
        idea(
            1, kind: .recommendation, title: "Cover the reconnect path with an end-to-end test",
            rationale: "Reconnects resend verdicts, but only unit tests cover it. A scripted host drop would catch a regression in the replay.",
            prompt: "Add an e2e test that drops the host connection mid-approval and checks the verdict is resent once.",
            age: 300
        ),
        idea(
            2, kind: .question, title: "Should ended sessions stay listed for a day?",
            rationale: "Ended sessions vanish at once. Keeping them a day makes Resume easy, but the list grows.",
            prompt: nil, businessLogic: true, status: .discussing, age: 900
        ),
        idea(3, kind: .idea, title: "A weekly digest of decided requests", age: 1_800),
    ]

    static let thread: [ThreadMessage] = [
        message(1, .user, "What changed this week?", age: 1_200),
        message(2, .supervisor, "Three things:\n- flat layers\n- the timeline contract\n- the supervisor contract", age: 1_100),
        message(3, .user, "Keep ended sessions for a day, I think.", age: 800, idea: Fixtures.id(102)),
    ]

    static func budget(_ state: SupervisorBudget.State, spent: Double = 12, reason: String? = nil) -> SupervisorBudget {
        SupervisorBudget(
            state: state, monthlyCapUSD: 200, spentUSD: spent, periodStart: Fixtures.ago(86_400 * 10),
            periodEnd: Fixtures.ago(-86_400 * 20), reason: reason
        )
    }

    static func state(
        summary: ProjectSummary? = summary,
        ideas: [SupervisorIdea] = ideas,
        thread: [ThreadMessage] = thread,
        busy: Bool = false,
        project: String = path,
        notes: [SupervisorNote] = []
    ) -> ProjectSupervisorState {
        ProjectSupervisorState(projectPath: project, summary: summary, ideas: ideas, thread: thread, busy: busy, notes: notes)
    }
}

@MainActor
extension Models {
    /// The typical window with the mission-control project page open.
    static func projectPage(
        budget: SupervisorBudget? = ProjectFixtures.budget(.active),
        state: ProjectSupervisorState? = ProjectFixtures.state(),
        path: String = ProjectFixtures.path
    ) -> AppModel {
        let model = typical()
        if let budget {
            model.apply(.supervisorBudget(budget))
        }
        model.openProject(path)
        if let state {
            model.apply(.projectState(state))
        }
        return model
    }
}
