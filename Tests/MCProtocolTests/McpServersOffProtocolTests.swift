import Foundation
import Testing
@testable import MCProtocol

/// MCP2: the wire of "Use in Octopod": the set the host sends, the request that changes it,
/// the feature both need, and the presence statement that binds the exact names.
@Suite struct McpServersOffProtocolTests {
    static let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: 1_000), signature: Data([1]))

    @Test func theMessagesRoundTripAndNeedTheFeature() throws {
        let messages: [ClientMessage] = [
            .setMcpServersOff(agent: .claude, names: ["claude.ai Gmail", "example-server"], off: true),
            .setMcpServersOff(agent: .claude, names: ["example-server"], off: false, proof: Self.proof),
        ]
        for message in messages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
            #expect(message.requiredFeature == .mcpUseInOctopod)
            #expect(!message.isServed(by: [.mcpServers]) && message.isServed(by: [.mcpUseInOctopod]))
            #expect(message.requestName == RequestName.setMcpServersOff)
            #expect(message.errorSubject.itemId == AgentKind.claude.rawValue)
        }
        #expect(HostFeature.current.contains(.mcpUseInOctopod))
        let reply = ServerMessage.mcpServersOff(McpServersOff(agent: .claude, names: ["b", "a"]))
        #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(reply)) == reply)
    }

    @Test func theSetIsSortedWithEachNameOnce() {
        let off = McpServersOff(agent: .claude, names: ["claude.ai Gmail", "b", "claude.ai Gmail", "a"])
        #expect(off.names == ["a", "b", "claude.ai Gmail"])
        #expect(McpServersOff(agent: .claude, names: []).names.isEmpty)
    }

    @Test func onlyClaudeHasAPerSessionSwitch() {
        #expect(McpServersOff.supports(.claude))
        #expect(!McpServersOff.supports(.codex) && !McpServersOff.supports(.unknown))
    }

    @Test func aClaudeAiConnectorIsKnownByItsName() {
        #expect(McpServersOff.isConnector("claude.ai Google Drive"))
        #expect(!McpServersOff.isConnector("claude.ai"))
        #expect(!McpServersOff.isConnector("my claude.ai Gmail"))
        #expect(!McpServersOff.isConnector("example-server"))
        #expect(McpServersOff.connectorSettings.absoluteString == "https://claude.ai/settings/connectors")
    }

    /// A kept name goes back to the agent exactly as it listed it: nothing hidden, bounded.
    @Test func aNameIsBoundedAndHidesNothing() {
        let accepted = ["claude.ai Polar Analytics", "example-server", "a", "émoji-🙂", "cafe\u{301}", String(repeating: "n", count: 128)]
        for name in accepted { #expect(McpServersOff.isName(name), "\(name)") }
        let refused = [
            "", String(repeating: "n", count: 129), String(repeating: "🙂", count: 129), "bad\u{1B}[31m", "line\nbreak",
            "rtl\u{202E}x", "zero\u{200B}width", "nul\u{0}", "sep\u{2028}x", "tab\tname",
        ]
        for name in refused { #expect(!McpServersOff.isName(name), "\(name.debugDescription)") }
        #expect(McpServersOff.isName("-leading"))
    }

    @Test func theStatementBindsTheNamesTheAgentAndTheDirection() throws {
        let off = PresenceStatement.mcpUse(agent: .claude, names: ["b", "a", "a"], off: true)
        #expect(off == PresenceStatement.mcpUse(agent: .claude, names: ["a", "b"], off: true))
        #expect(off != PresenceStatement.mcpUse(agent: .claude, names: ["a"], off: true))
        #expect(off != PresenceStatement.mcpUse(agent: .claude, names: ["a", "b"], off: false))
        #expect(off != PresenceStatement.mcpUse(agent: .codex, names: ["a", "b"], off: true))
        // The separator is a NUL, which no name the host keeps can hold.
        #expect(!McpServersOff.isName("a\u{0}b"))
        let at = Date(timeIntervalSince1970: 1_000)
        let line = String(decoding: off.message(signedAt: at), as: UTF8.self)
        #expect(line.hasPrefix("mc-presence-1|mcp-use|claude|off|"))
        let on = String(decoding: PresenceStatement.mcpUse(agent: .claude, names: ["a", "b"], off: false).message(signedAt: at), as: UTF8.self)
        #expect(on.contains("|mcp-use|claude|on|"))
    }
}
