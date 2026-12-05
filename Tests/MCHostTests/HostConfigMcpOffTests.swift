import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP2: the servers turned off in Octopod, as the host config keeps them.
@Suite struct HostConfigMcpOffTests {
    static let base = HostConfig(
        projectRoots: ["~/code"], ntfy: NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "mc-topic", enabled: false),
        claudePath: "/opt/claude/bin/claude", tmuxPath: "/opt/homebrew/bin/tmux")

    @Test func aFileFromBeforeHasNoneAndAChangeIsACopy() throws {
        #expect(Self.base.mcpOff == nil && Self.base.mcpServersOff(.claude).isEmpty)
        let off = Self.base.settingMcpOff(["b", "a"], for: .claude)
        #expect(off.mcpOff == ["claude": ["a", "b"]] && Self.base.mcpOff == nil)
        #expect(off.mcpServersOff(.claude) == ["a", "b"] && off.mcpServersOff(.codex).isEmpty)
        #expect(off.settingMcpOff([], for: .claude).mcpOff == nil)
        let decoded = try JSONDecoder().decode(HostConfig.self, from: JSONEncoder().encode(off))
        #expect(decoded.mcpOff == off.mcpOff)
        try decoded.validate()
    }

    @Test func aListTheHostWouldNotKeepMakesTheFileInvalid() {
        let bad: [[String: [String]]] = [
            ["codex": ["files"]], ["someone": ["files"]], ["claude": ["files", "files"]], ["claude": ["bad\u{202E}name"]],
            ["claude": [""]], ["claude": (0...McpServersOff.maxNames).map { "s\($0)" }],
        ]
        for lists in bad {
            var config = Self.base
            config.mcpOff = lists
            #expect(throws: HostConfigError.self) { try config.validate() }
        }
    }
}
