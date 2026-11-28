import Foundation
import Testing
@testable import MCProtocol

struct SupervisorContractTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)
    static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000AB")!

    static let idea = SupervisorIdea(
        id: id, projectPath: "/p/atelier", kind: .recommendation, title: "Lazy-load gallery images",
        rationale: "LCP 3.9 s", proposedPrompt: "Make gallery images lazy", businessLogic: false, status: .new, createdAt: at
    )
    static let message = ThreadMessage(id: id, projectPath: "/p/atelier", role: .supervisor, body: "Hi", at: at, ideaId: id)
    static let summary = ProjectSummary(projectPath: "/p/atelier", generatedAt: at, headSha: "abc123", body: "# Summary")
    static let budget = SupervisorBudget(
        state: .limited, monthlyCapUSD: 200, spentUSD: 161.5, periodStart: at, periodEnd: at.addingTimeInterval(86_400 * 30), reason: "past $160"
    )

    @Test func serverMessagesRoundTrip() throws {
        let messages: [ServerMessage] = [
            .projectState(ProjectSupervisorState(projectPath: "/p/atelier", summary: Self.summary, ideas: [Self.idea], thread: [Self.message], busy: true)),
            .projectState(ProjectSupervisorState(projectPath: "/p/x", summary: nil, ideas: [], thread: [], busy: false)),
            .ideaUpdated(Self.idea),
            .threadMessage(Self.message),
            .projectSummary(Self.summary),
            .supervisorBudget(Self.budget),
            .newSessionDraft(projectPath: "/p/atelier", prompt: "Make gallery images lazy"),
        ]
        for message in messages {
            #expect(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(message)) == message)
        }
    }

    @Test func clientMessagesRoundTrip() throws {
        let messages: [ClientMessage] = [
            .openProject(projectPath: "/p"), .closeProject(projectPath: "/p"), .refreshProjectSummary(projectPath: "/p"),
            .requestIdeas(projectPath: "/p"), .acceptIdea(id: Self.id), .dismissIdea(id: Self.id, reason: nil),
            .dismissIdea(id: Self.id, reason: "not now"), .sendThreadMessage(projectPath: "/p", text: "why?", ideaId: nil),
        ]
        for message in messages {
            #expect(try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message)) == message)
        }
    }
}
