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

    // MARK: U12: start time, launching call and tokens

    static let started = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theNewFieldsRoundTripAndAreOmittedWhenUnknown() throws {
        let full = BackgroundTaskInfo(
            id: "a1", kind: .agent, summary: "Review", startedAt: Self.started, toolUseId: "toolu_01", tokens: 12_345)
        try roundTrip(full)
        let json = String(decoding: try LineCodec.encode(full), as: UTF8.self)
        #expect(json.contains(#""toolUseId":"toolu_01""#))
        #expect(json.contains(#""tokens":12345"#))
        #expect(json.contains(#""startedAt":""#))
        let bare = String(decoding: try LineCodec.encode(Self.watch), as: UTF8.self)
        #expect(!bare.contains("startedAt") && !bare.contains("toolUseId") && !bare.contains("tokens"))
    }

    @Test func anOlderHostsTaskHasNoneOfTheNewFields() throws {
        let task = try LineCodec.decode(BackgroundTaskInfo.self, from: Data(#"{"id":"t1","kind":"shell","summary":"x"}"#.utf8))
        #expect(task.startedAt == nil && task.toolUseId == nil && task.tokens == nil)
    }

    @Test func outOfBoundsNewFieldsReadAsUnknownNotAsAFailure() throws {
        let long = String(repeating: "u", count: BackgroundTaskInfo.maxToolUseIdBytes + 1)
        let cases = [
            #""startedAt":"yesterday","toolUseId":"","tokens":-1"#,
            #""startedAt":7,"toolUseId":"\#(long)","tokens":1e300"#,
            #""toolUseId":5,"tokens":"many""#,
            #""tokens":\#(TokenCount.max + 1)"#,
        ]
        for fields in cases {
            let task = try LineCodec.decode(BackgroundTaskInfo.self, from: Data(#"{"id":"t1","kind":"agent","# .utf8) + Data(fields.utf8) + Data("}".utf8))
            #expect(task.id == "t1" && task.kind == .agent)
            #expect(task.startedAt == nil && task.toolUseId == nil && task.tokens == nil)
        }
    }

    @Test func theInitializerDropsOutOfBoundsValues() {
        let task = BackgroundTaskInfo(id: "t", kind: .agent, summary: "", toolUseId: "", tokens: -5)
        #expect(task.toolUseId == nil && task.tokens == nil)
        #expect(BackgroundTaskInfo(id: "t", kind: .agent, summary: "", tokens: TokenCount.max).tokens == TokenCount.max)
        #expect(TokenCount.valid(0) == 0)
        #expect(TokenCount.valid(nil) == nil)
        #expect(TokenCount.valid(number: 1e3) == 1_000)
        #expect(TokenCount.valid(number: .nan) == nil && TokenCount.valid(number: .infinity) == nil && TokenCount.valid(number: -1) == nil)
        #expect(TokenCount.valid(number: 12.5) == nil && TokenCount.valid(number: 1e300) == nil)
    }

    @Test func aTaskGainsItsTokens() {
        let task = BackgroundTaskInfo(id: "t", kind: .agent, summary: "s", startedAt: Self.started, toolUseId: "u")
        let counted = task.with(tokens: 40)
        #expect(counted.tokens == 40 && counted.startedAt == Self.started && counted.toolUseId == "u" && counted.summary == "s")
        #expect(task.with(startedAt: nil).startedAt == nil)
    }
}
