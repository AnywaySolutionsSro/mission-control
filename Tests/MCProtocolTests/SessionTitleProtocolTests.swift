import Foundation
import Testing
@testable import MCProtocol

/// W4-NAME: the session's optional name on the wire, the rename message and the one check
/// both sides make.
@Suite struct SessionTitleProtocolTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    static let named = Fixtures.session.with(title: "Login bug")

    @Test func titlesAndRenamesRoundTrip() throws {
        try roundTrip(Self.named)
        try roundTrip(HostEvent.sessionUpdated(Self.named))
        try roundTrip(ClientMessage.renameSession(sessionId: "s", title: "Fix CI"))
        try roundTrip(ClientMessage.renameSession(sessionId: "s", title: nil))
        try roundTrip(ClientMessage.startSession(projectPath: "/p", prompt: nil, title: "Named"))
    }

    @Test func noTitleIsOmittedOnTheWire() throws {
        let json = String(decoding: try LineCodec.encode(Fixtures.session), as: UTF8.self)
        #expect(!json.contains("title"))
        let named = String(decoding: try LineCodec.encode(Self.named), as: UTF8.self)
        #expect(named.contains(#""title":"Login bug""#))
    }

    @Test func aMalformedOrEmptyTitleReadsAsNone() throws {
        let base = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":"2027-01-15T08:00:00Z""#
        for extra in [#","title":42}"#, #","title":""}"#, "}"] {
            let session = try LineCodec.decode(SessionInfo.self, from: Data((base + extra).utf8))
            #expect(session.title == nil)
            #expect(session.displayName == "n")
        }
    }

    @Test func otherChangesKeepTheTitle() {
        let session = Self.named
        #expect(session.with(status: .working, lastActivity: Fixtures.date).title == "Login bug")
        #expect(session.with(needsTerminal: true).title == "Login bug")
        #expect(session.with(model: "Opus", contextUsedPercent: 1, costUSD: 2).title == "Login bug")
        #expect(session.with(backgroundTasks: nil).title == "Login bug")
        #expect(session.with(trustPrompt: .folder).title == "Login bug")
        #expect(session.with(title: nil).title == nil)
        #expect(session.displayName == "Login bug")
    }

    @Test(arguments: [
        (nil, nil), ("", nil), ("  \n ", nil), ("  Fix  the   CI ", "Fix the CI"), ("Café ☕️", "Café ☕"),
    ] as [(String?, String?)])
    func acceptedNames(_ raw: String?, _ stored: String?) {
        #expect(SessionTitle.check(raw) == .success(stored))
    }

    @Test func refusedNames() {
        let exact = String(repeating: "é", count: SessionTitle.maxLength)
        #expect(SessionTitle.check(exact) == .success(exact))
        #expect(SessionTitle.check(exact + "x") == .failure(SessionTitle.tooLong))
        for raw in ["a\nb", "tab\there", "\u{1B}[31mred", "a\u{2028}b", "del\u{7F}"] {
            #expect(SessionTitle.check(raw) == .failure(SessionTitle.control))
        }
        #expect(SessionTitle.check("\u{200B}\u{200E}") == .failure(SessionTitle.invisible))
        #expect(SessionTitle.control.message.contains("line breaks"))
    }
}
