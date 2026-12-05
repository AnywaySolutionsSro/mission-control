import Foundation
import Testing
@testable import MCProtocol

/// Project logos on the wire: every addition is optional, and older peers still read.
@Suite struct ProjectLogoProtocolTests {
    static let candidate = ProjectLogoCandidate(relativePath: "public/logo.png", thumbnail: Data([0x89, 0x50, 0x4E, 0x47]))

    func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try LineCodec.decode(T.self, from: try LineCodec.encode(value).dropLast())
    }

    @Test func aProjectWithoutALogoReadsAndWritesAsBefore() throws {
        let old = try JSONDecoder().decode(ProjectInfo.self, from: Data(#"{"name":"demo","path":"/p/demo"}"#.utf8))
        #expect(old == ProjectInfo(name: "demo", path: "/p/demo"))
        #expect(old.logoHash == nil)
        let written = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
        #expect(!written.contains("logoHash"))
        let withLogo = ProjectInfo(name: "demo", path: "/p/demo", logoHash: "ab12")
        #expect(try roundTrip(withLogo) == withLogo)
        #expect(withLogo != old)
    }

    @Test func theLogoMessagesRoundTrip() throws {
        let requests: [ClientMessage] = [
            .fetchProjectLogo(projectPath: "/p/demo"),
            .findProjectLogos(projectPath: "/p/demo"),
            .setProjectLogo(projectPath: "/p/demo", candidatePath: "logo.svg"),
            .setProjectLogo(projectPath: "/p/demo", image: Data([1, 2, 3])),
            .setProjectLogo(projectPath: "/p/demo"),
        ]
        for request in requests {
            #expect(try roundTrip(request) == request)
        }
        // Neither source on the wire: a request to clear.
        let bare = try JSONDecoder().decode(ClientMessage.self, from: Data(#"{"setProjectLogo":{"projectPath":"/p"}}"#.utf8))
        #expect(bare == .setProjectLogo(projectPath: "/p"))
        let answers: [ServerMessage] = [
            .projectLogo(ProjectLogo(projectPath: "/p/demo", hash: "ab", png: Data([9, 8, 7]))),
            .projectLogoCandidates(projectPath: "/p/demo", items: [Self.candidate]),
            .projectLogoCandidates(projectPath: "/p/demo", items: []),
        ]
        for answer in answers {
            #expect(try roundTrip(answer) == answer)
        }
        #expect(Self.candidate.id == "public/logo.png")
    }

    @Test func theNewProposalsRoundTripAndUnknownOnesStayUnknown() throws {
        let actions: [ThreadAction] = [
            .startSession(ideaId: nil, prompt: "Go"),
            .chooseProjectLogo(projectPath: "/p/demo", candidates: [Self.candidate]),
            .replyToSession(sessionId: "s-1", text: "Run the tests."),
        ]
        for action in actions {
            let data = try JSONEncoder().encode(action)
            #expect(try JSONDecoder().decode(ThreadAction.self, from: data) == action)
        }
        #expect(try JSONDecoder().decode(ThreadAction.self, from: Data(#"{"launchMissiles":{}}"#.utf8)) == .unknown)
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(ThreadAction.unknown) }

        // A message whose proposal is malformed still arrives, without it.
        let encoder = JSONEncoder()
        let message = ThreadMessage(
            id: UUID(), projectPath: "/p/demo", role: .supervisor, body: "Pick one.", at: Date(timeIntervalSince1970: 0),
            ideaId: nil, action: actions[1])
        #expect(try JSONDecoder().decode(ThreadMessage.self, from: try encoder.encode(message)) == message)
        var object = try JSONDecoder().decode([String: JSONValue].self, from: try encoder.encode(message))
        object["action"] = .object(["chooseProjectLogo": .object(["projectPath": .string("/p/demo")])])
        #expect(try JSONDecoder().decode(ThreadMessage.self, from: try encoder.encode(object)).action == nil)
        object["action"] = .object(["replyToSession": .object(["text": .number(4)])])
        #expect(try JSONDecoder().decode(ThreadMessage.self, from: try encoder.encode(object)).action == nil)
    }

    @Test func theBoundsFitOneProtocolLine() {
        // Base64 grows bytes by a third; a logo, a list of candidates and a proposal each fit a line.
        #expect(ProjectLogoLimits.maxPNGBytes * 4 / 3 < LineCodec.maxLineBytes)
        #expect(ProjectLogoLimits.maxCandidateBytes * 4 / 3 + ProjectLogoLimits.maxCandidates * ProjectLogoLimits.maxPathBytes * 2
            < LineCodec.maxLineBytes)
        #expect(ProjectLogoLimits.maxProposedBytes < ProjectLogoLimits.maxCandidateBytes)
        #expect(ProjectLogoLimits.thumbnailPixels < ProjectLogoLimits.maxPixels)
        #expect(ProjectLogoLimits.maxSourceBytes == 1 << 20)
        #expect(ProjectLogoLimits.maxProposed <= ProjectLogoLimits.maxCandidates)
    }
}
