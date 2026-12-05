import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP2 end to end, over Claude's own stream: an engine drives a real `ClaudeSession` on a
/// hand-driven transport. A claude.ai connector turned off in Octopod is turned off with
/// `mcp_toggle` once the session lists it, and then no longer asks for a sign-in.
@Suite(.timeLimit(.minutes(1))) struct ClaudeMcpOffStreamTests {
    typealias H = SessionHarness
    static let connector = "claude.ai Gmail"

    static func respond(_ transport: HandTransport, to request: JSONValue?, with body: String) {
        let id = request?["request_id"]?.stringValue ?? ""
        transport.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(body)}}"#)
    }

    static func requests(_ transport: HandTransport, _ subtype: String) -> [JSONValue] {
        transport.written.filter { $0["type"]?.stringValue == "control_request" && $0["request"]?["subtype"]?.stringValue == subtype }
    }

    @Test func aTurnedOffConnectorIsToggledOffAfterInitAndStopsAskingForASignIn() async throws {
        let transport = HandTransport()
        let driver: ScriptedRuntime.Driver = { spec, _ in H.session(transport, spec: spec) }
        let h = try await EngineHarness(scripts: [:], drivers: [.claude: driver])
        defer { h.cleanup() }
        try h.config.save(to: h.paths.config)
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.connector], off: true))
        let events = await h.subscribe()
        let starting = Task { try await h.start() }
        await H.eventually("initialize") { transport.written.count == 1 }
        Self.respond(transport, to: transport.written.first, with: H.reply)
        let id = try await starting.value
        // Right after the first catalog the engine asks for the servers: none listed yet.
        await H.eventually("mcp_status") { Self.requests(transport, "mcp_status").count == 1 }
        Self.respond(transport, to: Self.requests(transport, "mcp_status").first, with: #"{"mcpServers":[]}"#)
        // The init lists the connector as needing a sign-in, and another server.
        let servers = #"[{"name":"\#(Self.connector)","status":"needs-auth"},{"name":"example-server","status":"needs-auth"}]"#
        transport.send(#"{"type":"system","subtype":"init","session_id":"\#(id)","permissionMode":"default","apiKeySource":"none","mcp_servers":\#(servers)}"#)
        await H.eventually("mcp_toggle") { Self.requests(transport, "mcp_toggle").count == 1 }
        let toggle = try #require(Self.requests(transport, "mcp_toggle").first)
        #expect(toggle["request"] == ["subtype": "mcp_toggle", "serverName": .string(Self.connector), "enabled": false])
        Self.respond(transport, to: toggle, with: "{}")
        // Then the servers again, as the agent now has them.
        await H.eventually("mcp_status again") { Self.requests(transport, "mcp_status").count == 2 }
        let after = #"{"mcpServers":[{"name":"\#(Self.connector)","status":"disabled"},{"name":"example-server","status":"needs-auth"}]}"#
        Self.respond(transport, to: Self.requests(transport, "mcp_status").last, with: after)
        let off = McpServerInfo(name: Self.connector, state: .disabled, toolCount: nil)
        #expect(await eventually {
            events.messages.contains { if case .sessionCatalog(let c) = $0 { c.sessionId == id && c.mcp.contains(off) } else { false } }
        })
        // Exactly one toggle: the server Octopod keeps on is left alone.
        #expect(Self.requests(transport, "mcp_toggle").count == 1)
    }
}
