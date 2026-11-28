import Foundation
import Testing
@testable import MCProtocol

@Suite struct BackgroundTasksProtocolTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    static let watch = BackgroundTaskInfo(id: "bixb61na7", kind: .shell, summary: "gh run watch 46160570800 --exit-status")
    static let review = BackgroundTaskInfo(id: "a36171d14817aa7cc", kind: .agent, summary: "Fable review of design")
    static let withTasks = Fixtures.session.with(status: .idle, lastActivity: Fixtures.date)
        .with(backgroundTasks: [watch, review])

    @Test func backgroundTasksRoundTrip() throws {
        try roundTrip(Self.withTasks)
        try roundTrip(HostEvent.sessionUpdated(Self.withTasks))
        try roundTrip(Self.watch)
    }

    @Test func noBackgroundTasksAreOmittedOnTheWire() throws {
        let json = String(decoding: try LineCodec.encode(Fixtures.session), as: UTF8.self)
        #expect(!json.contains("backgroundTasks"))
        let full = String(decoding: try LineCodec.encode(Self.withTasks), as: UTF8.self)
        #expect(full.contains(#""backgroundTasks":[{"#))
        #expect(full.contains(#""kind":"shell""#))
    }

    @Test func otherChangesKeepTheBackgroundTasks() {
        let session = Self.withTasks
        #expect(session.with(status: .working, lastActivity: Fixtures.date).backgroundTasks == [Self.watch, Self.review])
        #expect(session.with(needsTerminal: true).backgroundTasks?.count == 2)
        #expect(session.with(model: "Opus", contextUsedPercent: 1, costUSD: 2).backgroundTasks?.count == 2)
        #expect(session.with(backgroundTasks: nil).backgroundTasks == nil)
        #expect(session.with(backgroundTasks: nil).status == .idle)
    }

    @Test func malformedBackgroundTasksDecodeAsNone() throws {
        let base = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":"2027-01-15T08:00:00Z""#
        let wrongType = try LineCodec.decode(SessionInfo.self, from: Data((base + #","backgroundTasks":"lots"}"#).utf8))
        #expect(wrongType.backgroundTasks == nil)
        let noId = try LineCodec.decode(SessionInfo.self, from: Data((base + #","backgroundTasks":[{"kind":"shell"}]}"#).utf8))
        #expect(noId.backgroundTasks == nil)
        #expect(noId.status == .idle)
    }

    @Test func anUnknownKindAndAMissingSummaryAreTolerated() throws {
        let json = #"{"id":"t1","kind":"monitor"}"#
        let task = try LineCodec.decode(BackgroundTaskInfo.self, from: Data(json.utf8))
        #expect(task == BackgroundTaskInfo(id: "t1", kind: .unknown, summary: ""))
        let bare = try LineCodec.decode(BackgroundTaskInfo.self, from: Data(#"{"id":"t2"}"#.utf8))
        #expect(bare.kind == .unknown)
    }

    @Test func aHostSendsAtMostTheBoundedNumberOfTasks() throws {
        let many = (0..<(BackgroundTaskInfo.maxTasks + 10)).map { BackgroundTaskInfo(id: "t\($0)", kind: .shell, summary: "x") }
        let data = try LineCodec.encode(Fixtures.session.with(backgroundTasks: many))
        let decoded = try LineCodec.decode(SessionInfo.self, from: data.dropLast())
        #expect(decoded.backgroundTasks?.count == BackgroundTaskInfo.maxTasks)
        #expect(decoded.backgroundTasks?.first?.id == "t0")
    }
}
