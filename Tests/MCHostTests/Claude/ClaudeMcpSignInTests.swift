import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP1: Claude signs a server in through `mcp_authenticate` (the shape the installed CLI's
/// own handler answers with; no live answer was recorded), and the page is handed on only
/// when it is a plain https address.
@Suite(.timeLimit(.minutes(1))) struct ClaudeMcpSignInTests {
    private typealias H = SessionHarness
    private typealias C = CommandHarness

    static let listed = #"{"mcpServers":[{"name":"example-server","status":"needs-auth"}]}"#
    static let page = "https://auth.example.com/authorize?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A43117%2Fcallback"

    static func session(answering body: String, more: [String] = []) async throws -> (ClaudeSession, ScriptedTransport) {
        let script = H.script([C.expect("mcp_status"), C.answer(listed), C.expect("mcp_authenticate", as: "au"), C.answer(body, to: "au")] + more)
        let (session, transport) = H.make(script)
        try await session.start()
        _ = try await session.perform(.mcpList)
        return (session, transport)
    }

    @Test func aServerThatNeedsASignInGetsItsPage() async throws {
        let body = #"{"authUrl":"\#(Self.page)","requiresUserAction":true,"callbackExpected":true,"redirectScheme":"localhost","callbackPort":43117}"#
        let (session, transport) = try await Self.session(answering: body)
        #expect(try await session.perform(.mcpLogin(server: "example-server")) == .signInPage(url: Self.page, callbackPort: 43117))
        #expect(C.request(transport.written.last) == ["subtype": "mcp_authenticate", "serverName": "example-server"])
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aServerThatNeedsNoSignInAnswersWithTheListAsItIsNow() async throws {
        let now = #"{"mcpServers":[{"name":"example-server","status":"connected","tools":[{"name":"a"}]}]}"#
        let (session, transport) = try await Self.session(
            answering: #"{"requiresUserAction":false,"callbackExpected":false}"#, more: [C.expect("mcp_status", as: "r2"), C.answer(now, to: "r2")])
        let output = try await session.perform(.mcpLogin(server: "example-server"))
        #expect(output == .mcp([McpServerInfo(name: "example-server", state: .connected, toolCount: 1)]))
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aPageOctopodWouldNotOpenIsRefused() async throws {
        let (session, _) = try await Self.session(answering: #"{"authUrl":"http://auth.example.com/x","requiresUserAction":true}"#)
        await #expect(throws: AgentFailure.refused("unreadable answer")) { _ = try await session.perform(.mcpLogin(server: "example-server")) }
    }

    @Test func onlyAListedServerIsSignedIn() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        await #expect(throws: AgentFailure.refused("unknown server")) { _ = try await session.perform(.mcpLogin(server: "example-server")) }
        await #expect(throws: AgentFailure.refused("server name")) { _ = try await session.perform(.mcpLogin(server: "bad\u{1B}name")) }
        #expect(transport.written.count == 1)
    }

    /// The CLI waits on `callbackPort`: the page must send the browser back to exactly that
    /// port. A page whose `redirect_uri` names another port (another session's, say) is
    /// refused, and so is one with a loopback return while the CLI expects none.
    @Test func thePagesReturnMustBeThePortTheCLIWaitsOn() {
        func answer(_ url: String, expected: Bool, port: JSONValue?) -> JSONValue {
            var reply: [String: JSONValue] = ["authUrl": .string(url), "requiresUserAction": true, "callbackExpected": .bool(expected)]
            if let port { reply["callbackPort"] = port }
            return .object(reply)
        }
        #expect(ClaudeReplies.signIn(answer(Self.page, expected: true, port: 43117)) == .page(Self.page, callbackPort: 43117))
        let otherSession = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A5173%2Fcallback"
        #expect(ClaudeReplies.signIn(answer(otherSession, expected: true, port: 43117)) == nil)
        #expect(ClaudeReplies.signIn(answer(Self.page, expected: true, port: nil)) == nil)
        #expect(ClaudeReplies.signIn(answer(Self.page, expected: true, port: 0)) == nil)
        #expect(ClaudeReplies.signIn(answer(Self.page, expected: true, port: 70_000)) == nil)
        #expect(ClaudeReplies.signIn(answer(Self.page, expected: true, port: "43117")) == nil)
        #expect(ClaudeReplies.signIn(answer("https://auth.example.com/authorize", expected: true, port: 43117)) == nil)
        // A claude.ai connector: no callback here, so no loopback return either.
        let connector = "https://claude.ai/connect/example"
        #expect(ClaudeReplies.signIn(answer(connector, expected: false, port: nil)) == .page(connector, callbackPort: nil))
        #expect(ClaudeReplies.signIn(answer(Self.page, expected: false, port: 43117)) == nil)
    }

    @Test func theAnswerIsReadStrictly() {
        #expect(ClaudeReplies.signIn(["authUrl": .string("https://claude.ai/x"), "requiresUserAction": true]) == .page("https://claude.ai/x", callbackPort: nil))
        #expect(ClaudeReplies.signIn(["requiresUserAction": false]) == .signedIn)
        let refused: [JSONValue] = [
            [:], ["authUrl": .string(Self.page)], ["authUrl": .string(Self.page), "requiresUserAction": "yes"],
            ["requiresUserAction": true], ["authUrl": 3, "requiresUserAction": true],
            ["authUrl": "https://user:pw@auth.example.com/x", "requiresUserAction": true],
            ["authUrl": "https://exämple.com/x", "requiresUserAction": true],
            ["authUrl": "https://auth.example.com/a b", "requiresUserAction": true],
            ["authUrl": "https://auth.example.com/a\\b", "requiresUserAction": true],
            ["authUrl": "javascript:alert(1)", "requiresUserAction": true],
            ["authUrl": "https:///nohost", "requiresUserAction": true],
            ["authUrl": .string("https://auth.example.com/" + String(repeating: "a", count: 2_048)), "requiresUserAction": true],
        ]
        for reply in refused {
            #expect(ClaudeReplies.signIn(reply) == nil, "\(reply)")
        }
    }

    @Test func theRequestIsTheCLIsOwn() throws {
        let line = ClaudeOutbound.mcpAuthenticate("example-server").line(requestId: "r1")
        let sent = try JSONDecoder().decode(JSONValue.self, from: line)
        #expect(sent["request"] == ["subtype": "mcp_authenticate", "serverName": "example-server"])
    }
}
