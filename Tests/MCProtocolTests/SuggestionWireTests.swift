import Foundation
import Testing
@testable import MCProtocol

@Suite struct SuggestionWireTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func suggestion(_ action: Suggestion.Action, kind: Suggestion.Kind = .brewFormula) -> Suggestion {
        Suggestion(
            id: "\(kind.rawValue):ripgrep", kind: kind, subject: "ripgrep", projectPath: nil,
            title: "Update ripgrep", detail: "14.1.0 → 14.1.1", urgency: .soon,
            facts: "14.1.0->14.1.1", action: action, firstSeen: date)
    }

    private func roundTrip(_ value: Suggestion) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(Suggestion.self, from: data.dropLast()) == value)
    }

    @Test func everyActionRoundTrips() throws {
        let actions: [Suggestion.Action] = [
            .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", "ripgrep"]),
            .copyCommand(["brew", "upgrade", "--cask", "iterm2"]), .updateAgent(.codex),
            .openSoftwareUpdate, .reviewCleanup, .openDoctor(prompt: "MCP server github needs sign-in"),
            .openIdea(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!), .none,
        ]
        for action in actions { try roundTrip(Self.suggestion(action)) }
        var project = Self.suggestion(.none, kind: .idea)
        project = Suggestion(
            id: project.id, kind: .idea, subject: project.subject, projectPath: "/p", title: project.title,
            detail: project.detail, urgency: .urgent, facts: project.facts, action: .none, firstSeen: Self.date)
        try roundTrip(project)
    }

    @Test func unknownKindsAndActionsDecodeToUnknownAndNone() throws {
        let json = String(decoding: try LineCodec.encode(Self.suggestion(.reviewCleanup)), as: UTF8.self)
        let newer = json.replacingOccurrences(of: #""kind":"brewFormula""#, with: #""kind":"cargoGlobal""#)
            .replacingOccurrences(of: #""type":"reviewCleanup""#, with: #""type":"rebootStudio""#)
            .replacingOccurrences(of: #""urgency":"soon""#, with: #""urgency":"critical""#)
        let decoded = try LineCodec.decode(Suggestion.self, from: Data(newer.utf8))
        #expect(decoded.kind == .unknown)
        #expect(decoded.action == .none)
        #expect(decoded.urgency == .info)
    }

    @Test func aKnownActionWithAMalformedPayloadDecodesToNone() throws {
        let decoder = JSONDecoder()
        for raw in [#"{"type":"runUpdate","command":"brew upgrade"}"#, #"{"type":"updateAgent"}"#,
                    #"{"type":"openIdea","id":"not-a-uuid"}"#, #"{"type":"copyCommand"}"#,
                    #"{"type":"openDoctor","prompt":7}"#, #"{"command":[]}"#] {
            #expect(try decoder.decode(Suggestion.Action.self, from: Data(raw.utf8)) == .none)
        }
        #expect(try decoder.decode(Suggestion.Action.self, from: Data(#"{"type":"updateAgent","agent":"gemini"}"#.utf8))
            == .updateAgent(.unknown))
        #expect(throws: DecodingError.self) { try decoder.decode(Suggestion.Action.self, from: Data("[]".utf8)) }
    }

    @Test func urgencyOrdersInfoSoonUrgent() {
        #expect(Suggestion.Urgency.info < .soon)
        #expect(Suggestion.Urgency.soon < .urgent)
        #expect(!(Suggestion.Urgency.urgent < .info))
        #expect(Suggestion.Urgency.allCases.sorted() == [.info, .soon, .urgent])
        #expect(Suggestion.Kind(rawValue: "brewCask") == .brewCask)
        #expect(Suggestion.Kind.fallback == .unknown)
    }

    @Test func theIdIsTheKindAndTheSubject() {
        #expect(Suggestion.id(kind: .npmGlobal, subject: "@scope/pkg") == "npmGlobal:@scope/pkg")
    }
}
