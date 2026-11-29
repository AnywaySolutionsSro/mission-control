import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP servers as the config files name them: never a value of an environment variable, a
/// header, an argument or a URL beyond its host.
@Suite struct McpCatalogTests {
    @Test func mcpServersShowNamesOfVariablesNeverTheirValues() throws {
        try DoctorHome.with { home in
            let lines = McpCatalog.servers(roots: home.roots)
            #expect(lines.first == "github · project-mcp · stdio · npx · env: GITHUB_TOKEN")
            #expect(!lines.joined().contains("ghp_"))
            #expect(lines == [
                "github · project-mcp · stdio · npx · env: GITHUB_TOKEN",
                "tracker · project-mcp · http · tracker.example.com · headers: Authorization, X-Team",
                "notes · claude-user · stdio · notes-mcp · env: NOTES_KEY",
                "local-db · claude-local · stdio · db-mcp",
                "remote · codex-config · http · mcp.example.com · env: REMOTE_TOKEN · headers: X-Workspace",
                "search · codex-config · stdio · search-mcp · env: SEARCH_API_KEY",
            ])
            expectNoSecret(lines.joined(separator: "\n"))
            // Without a project: the user's servers only.
            #expect(McpCatalog.servers(roots: home.userRoots).map { $0.prefix { $0 != " " } } == ["notes", "remote", "search"])
        }
    }

    @Test func theClaudeJsonFileIsNeverShownOnlyItsServerNamesAndTrustFlag() async throws {
        try await DoctorHome.with { home in
            let file = McpCatalog.claudeUserFile(roots: home.roots)
            #expect(file?.trusted == true)
            #expect(McpCatalog.snapshot(roots: home.roots).claudeTrusted == true && McpCatalog.snapshot(roots: home.roots).codexTrusted == true)
            #expect(McpCatalog.snapshot(roots: home.userRoots).codexTrusted == nil)
            #expect(file?.servers.map(\.name) == ["notes"] && file?.projectServers.map(\.name) == ["local-db"])
            #expect(McpCatalog.claudeUserFile(roots: home.userRoots)?.trusted == nil)
            // No target names it, and no tool returns anything else of it.
            #expect(ConfigTarget.allCases.allSatisfy { home.roots.path(of: $0)?.hasSuffix(".claude.json") == false })
            #expect(await home.call("agent_config", ["target": .string("claude-json")]) == .refused(DoctorReadTools.unknownTarget.reason))
            #expect(await home.call("read_hook_script", ["path": .string("~/.claude.json")]) == .refused(HookCatalog.neverRead.reason))
            for tool in DoctorReadTools.group.tools.map(\.name) {
                for target in ConfigTarget.allCases {
                    let outcome = await home.call(tool, ["target": .string(target.rawValue), "agent": .string("claude"), "path": .string("~/.claude.json")])
                    if case .text(let text) = outcome {
                        #expect(!text.contains("someone@example.com") && !text.contains("oauthAccount") && !text.contains("userID"))
                        expectNoSecret(text, "\(tool) \(target)")
                    }
                }
            }
            // A project the file does not list has no trust flag; one it lists as untrusted is false.
            try home.write(".claude.json", "{\"projects\": {\"\(home.project.path)\": {\"hasTrustDialogAccepted\": false}}}")
            #expect(McpCatalog.claudeUserFile(roots: home.roots)?.trusted == false)
            try home.write(".claude.json", "{\"projects\": {}}")
            #expect(McpCatalog.claudeUserFile(roots: home.roots)?.trusted == nil)
            try home.write(".claude.json", "not json")
            #expect(McpCatalog.claudeUserFile(roots: home.roots) == nil)
        }
    }

    @Test func hostileServerEntriesAreCleanedCutAndCounted() throws {
        try DoctorHome.with { home in
            let names = (0..<30).map { "\"N\($0)\": \"FAKEVALUE\($0)\"" }.joined(separator: ",")
            try home.write("code/demo/.mcp.json", """
            {"mcpServers": {
              "a\\u001b[31m\\u202e": {"command": "/x/\(String(repeating: "c", count: 300))", "env": {\(names)}},
              "ghp_FAKE0123456789abcdefghij0123456789": {"url": "not a url FAKEURL"},
              "odd": {"type": "FAKETYPE weird", "command": 7, "env": "FAKEENV", "headers": ["FAKEHEADER"]},
              "ws": {"type": "sse", "url": "https://u:FAKEPW@h.example.com:8443/p"},
              "bad": "FAKEBAD",
              "none": {},
              "\\u200b": {"command": "/"}
            }}
            """)
            try FileManager.default.removeItem(atPath: home.home.path + "/.claude.json")
            try FileManager.default.removeItem(atPath: home.home.path + "/.codex/config.toml")
            let lines = McpCatalog.servers(roots: home.roots)
            expectNoSecret(lines.joined(separator: "\n"))
            #expect(lines.contains("none · project-mcp · ? · ?"))
            // A name with nothing to show is "?".
            #expect(lines.contains("? · project-mcp · stdio · /"))
            #expect(lines.count == 6 && lines.allSatisfy { $0.utf8.count <= McpCatalog.maxLineBytes })
            #expect(!lines.joined().contains("\u{1B}") && !lines.joined().contains("\u{202E}"))
            #expect(lines.contains("odd · project-mcp · ? · ?"))
            #expect(lines.contains("ws · project-mcp · sse · h.example.com"))
            #expect(lines.contains { $0.hasPrefix("‹redacted› · project-mcp · http · ?") })
            #expect(lines.first?.contains("env: N0, N1, N10, N11") == true && lines.first?.contains("… 14 more") == true)
            // A command with its arguments in one string shows its program only, and a variable
            // name that is not one (the token itself, pasted there) is not shown.
            try home.write("code/demo/.mcp.json", #"{"mcpServers": {"inline": {"command": "/opt/bin/db-mcp --password FAKEINLINE"}, "empty": {"command": ""}, "hidden": {"command": "\u200b"}}}"#)
            try home.write(".codex/config.toml", "[mcp_servers.pasted]\nurl = \"https://h.example.com\"\nbearer_token_env_var = \"sk-FAKEPASTED0123456789\"\n[mcp_servers.lower]\ncommand = \"x\"\nbearer_token_env_var = \"lower_case\"\n")
            #expect(McpCatalog.servers(roots: home.roots) == [
                "empty · project-mcp · stdio · ?", "hidden · project-mcp · stdio · ?", "inline · project-mcp · stdio · db-mcp",
                "lower · codex-config · stdio · x · env: ‹redacted›", "pasted · codex-config · http · h.example.com · env: ‹redacted›",
            ])
            #expect(McpCatalog.isVariableName("_A1") && McpCatalog.isVariableName("GITHUB_TOKEN") && !McpCatalog.isVariableName(""))
            #expect(!McpCatalog.isVariableName("1A") && !McpCatalog.isVariableName("a") && !McpCatalog.isVariableName("A-B") && !McpCatalog.isVariableName(String(repeating: "A", count: 65)))
            try FileManager.default.removeItem(atPath: home.home.path + "/.codex/config.toml")
            // No more than 60 servers, and the count says how many there are.
            let many = (0..<80).map { "\"s\($0)\": {\"command\": \"c\"}" }.joined(separator: ",")
            try home.write("code/demo/.mcp.json", "{\"mcpServers\": {\(many)}}")
            let capped = McpCatalog.servers(roots: home.roots)
            #expect(capped.count == McpCatalog.maxServers + 1 && capped.last == "… 20 more servers not shown")
            #expect(McpCatalog.count(roots: home.roots) == 80)
            for text in ["[]", "{\"mcpServers\": []}", "nope"] {
                try home.write("code/demo/.mcp.json", text)
                #expect(McpCatalog.servers(roots: home.roots).isEmpty)
            }
        }
    }
}
