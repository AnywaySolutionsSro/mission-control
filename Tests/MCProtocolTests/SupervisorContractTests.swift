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

    // MARK: S4: starting a session from an idea or a proposal

    static let proposal = ThreadMessage(
        id: id, projectPath: "/p/atelier", role: .supervisor, body: "Here it is", at: at, ideaId: nil,
        action: .startSession(ideaId: id, prompt: "Make gallery images lazy"))

    func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test func acceptIdeaCarriesStartsSessionAndReadsTheOldShape() throws {
        for message: ClientMessage in [.acceptIdea(id: Self.id, startsSession: true), .acceptIdea(id: Self.id, startsSession: false)] {
            #expect(try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message)) == message)
        }
        let old = #"{"acceptIdea":{"id":"00000000-0000-0000-0000-0000000000AB"}}"#
        #expect(try decode(ClientMessage.self, old) == .acceptIdea(id: Self.id, startsSession: nil))
        #expect(String(decoding: try JSONEncoder().encode(ClientMessage.acceptIdea(id: Self.id)), as: UTF8.self) == old)
    }

    @Test func threadMessagesCarryAnActionTolerantly() throws {
        for message in [Self.proposal, ThreadMessage(
            id: Self.id, projectPath: "/p", role: .supervisor, body: "x", at: Self.at, ideaId: nil,
            action: .startSession(ideaId: nil, prompt: "Go"))]
        {
            #expect(try JSONDecoder().decode(ThreadMessage.self, from: JSONEncoder().encode(message)) == message)
            #expect(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(ServerMessage.threadMessage(message)))
                == .threadMessage(message))
        }
        // No action: encoded without the key, as before.
        #expect(!String(decoding: try JSONEncoder().encode(Self.message), as: UTF8.self).contains("action"))
        let base = #""id":"00000000-0000-0000-0000-0000000000AB","projectPath":"/p","role":"supervisor","body":"b","at":0"#
        #expect(try decode(ThreadMessage.self, "{\(base)}").action == nil)
        // An action from a newer host, or a malformed one, reads as none; the message still arrives.
        for action in [#"{"launch":{"x":1}}"#, #"{"startSession":{"ideaId":"nope","prompt":"x"}}"#,
                       #"{"startSession":{}}"#, #"{}"#, #""startSession""#, #"{"startSession":{"prompt":"a"},"other":{}}"#] {
            let message = try decode(ThreadMessage.self, "{\(base),\"action\":\(action)}")
            #expect(message.action == nil)
            #expect(message.body == "b")
        }
        #expect(try decode(ThreadAction.self, #"{"launch":{}}"#) == .unknown)
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(ThreadAction.unknown) }
        // A missing required field still fails the message itself.
        #expect(throws: DecodingError.self) { try decode(ThreadMessage.self, #"{"id":"00000000-0000-0000-0000-0000000000AB"}"#) }
    }

    @Test func anOlderHostReadsTheDoctorAreaAsUnknown() throws {
        #expect(try decode(SupervisorContext.Area.self, "\"doctor\"") == .doctor)
        #expect(SupervisorContext.Area.doctor.label == "Doctor")
        #expect(SupervisorContext(area: .doctor, excerpt: "").label == "Doctor")
        let encoded = try JSONEncoder().encode(SupervisorContext(area: .doctor, excerpt: ""))
        #expect(try JSONDecoder().decode(SupervisorContext.self, from: encoded) == SupervisorContext(area: .doctor, excerpt: ""))
        // The decoder of a host from before the doctor: an area it does not know reads as unknown,
        // and the host then attaches no context, so the message is answered as a normal chat.
        #expect(try decode(SupervisorContext.Area.self, "\"doctorV2\"") == .unknown)
        #expect(try decode(SupervisorContext.self, #"{"area":"surgery","excerpt":""}"#).area == .unknown)
    }
}
