import Foundation
import Testing
@testable import MCProtocol

struct TimelineTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    @Test(arguments: [
        TimelineItem.Kind.userMessage(text: "go"),
        .assistantText(text: "Done."),
        .toolCall(ToolCall(toolUseId: "t1", name: "Edit", summary: "a.swift", detail: "x", status: .succeeded,
                           durationMs: 12, filePath: "/p/a.swift", linesAdded: 3, linesRemoved: 1)),
        .toolCall(ToolCall(toolUseId: "t2", name: "Bash", summary: "ls", status: .running)),
        .plan([PlanStep(title: "Build", state: .done), PlanStep(title: "Crawl", state: .active)]),
        .unknown,
    ])
    func itemsRoundTrip(_ kind: TimelineItem.Kind) throws {
        let item = TimelineItem(id: "r1:0", at: Self.at, kind: kind)
        let data = try JSONEncoder().encode(item)
        #expect(try JSONDecoder().decode(TimelineItem.self, from: data) == item)
    }

    /// ZF2: a message a grant sent carries its author; one without reads as the user's, as an
    /// older host's does; an author this version does not know reads as `unknown`, never the user's.
    @Test func anAuthorTravelsWithAUserMessage() throws {
        let item = TimelineItem(id: "m", at: Self.at, kind: .userMessage(text: "go"), author: .supervisor)
        let data = try JSONEncoder().encode(item)
        #expect(String(decoding: data, as: UTF8.self).contains(#""author":"supervisor""#))
        #expect(try JSONDecoder().decode(TimelineItem.self, from: data) == item)
        let plain = try JSONEncoder().encode(item.authored(by: nil))
        #expect(!String(decoding: plain, as: UTF8.self).contains("author"))
        #expect(try JSONDecoder().decode(TimelineItem.self, from: plain).author == nil)
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: #""supervisor""#, with: #""robot""#)
        #expect(try JSONDecoder().decode(TimelineItem.self, from: Data(newer.utf8)).author == .unknown)
        #expect(HostFeature.current.contains(.messageAuthors))
    }

    @Test(arguments: [#"{"kind":"diagram","x":1}"#, #"{"text":"no kind"}"#])
    func unknownKindsDecodeAsUnknown(_ json: String) throws {
        #expect(try JSONDecoder().decode(TimelineItem.Kind.self, from: Data(json.utf8)) == .unknown)
    }

    @Test func timelineMessagesRoundTrip() throws {
        let messages: [ClientMessage] = [.watchTimeline(sessionId: "s", after: nil), .watchTimeline(sessionId: "s", after: "r1:0"), .unwatchTimeline(sessionId: "s")]
        for message in messages {
            #expect(try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message)) == message)
        }
        let server = ServerMessage.timeline(sessionId: "s", items: [TimelineItem(id: "a", at: Self.at, kind: .assistantText(text: "hi"))], reset: true)
        #expect(try JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(server)) == server)
    }
}
