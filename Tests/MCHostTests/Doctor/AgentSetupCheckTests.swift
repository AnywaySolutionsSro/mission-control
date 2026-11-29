import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The host's own check-up of the agents' setup: lines the host makes, and the problems it
/// can see without a model.
@Suite struct AgentSetupCheckTests {
    static func status(_ agent: AgentKind, version: String?, usable: Bool = true, loggedIn: Bool? = true) -> AgentStatus {
        AgentStatus(
            agent: agent, installed: version != nil, usable: usable, path: nil, version: version, loggedIn: loggedIn, loginExpiresAt: nil,
            updateAvailable: nil, latestVersion: nil, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false)
    }

    static let agents = [
        status(.claude, version: "\(ClaudeLaunch.minimumVersion) (Claude Code)"),
        status(.codex, version: "codex-cli 0.1.0", loggedIn: false),
    ]

    @Test func aHealthySetupListsAgentsTrustFilesAndCounts() throws {
        try DoctorHome.with { home in
            let report = AgentSetupCheck.run(roots: home.roots, agents: Self.agents)
            let text = report.lines.joined(separator: "\n")
            #expect(text.contains("claude: \(ClaudeLaunch.minimumVersion) (Claude Code) · supported · signed in"))
            #expect(text.contains("codex: codex-cli 0.1.0 · not supported (needs \(CodexVersionGate.supported)) · not signed in"))
            #expect(text.contains("folder trust: claude trusted · codex trusted"))
            #expect(text.contains("claude-user-settings: ~/.claude/settings.json · "))
            #expect(text.contains("codex-config: ~/.codex/config.toml · ") && text.contains("claude-project-local-settings: missing"))
            #expect(text.contains("hooks: claude 4 · codex 2") && text.contains("mcp servers: 6"))
            #expect(report.lines.filter { $0.contains(" bytes · modified 20") && $0.hasSuffix("Z · valid") }.count == 4)
            // The fixture's one flaw: the model is set for the user and for the project.
            #expect(report.problems.map(\.code) == ["same-key-in-user-and-project"])
            #expect(report.problems.first?.text == "\"model\" is set in claude-user-settings and claude-project-settings")
            #expect(text.hasSuffix("problems:\n- same-key-in-user-and-project: \"model\" is set in claude-user-settings and claude-project-settings"))
            expectNoSecret(text)
            #expect(text.utf8.count <= AgentSetupCheck.maxBytes)
        }
    }

    @Test func withoutAProjectOrAnyAgentItSaysSo() throws {
        try DoctorHome.with { home in
            let none = Self.status(.claude, version: nil, usable: false, loggedIn: nil)
            let broken = Self.status(.codex, version: nil, usable: false, loggedIn: nil)
            let odd = Self.status(.unknown, version: "v?", usable: false, loggedIn: nil)
            let report = AgentSetupCheck.run(roots: home.userRoots, agents: [none, broken, odd])
            let text = report.lines.joined(separator: "\n")
            #expect(text.contains("claude: not installed") && text.contains("codex: not installed") && !text.contains("unknown:"))
            #expect(text.contains("folder trust: no project attached") && !text.contains("claude-project-settings"))
            #expect(text.contains("hooks: claude 2 · codex 2") && text.contains("mcp servers: 3"))
            #expect(report.problems.isEmpty && text.hasSuffix("problems: none found"))
            let empty = AgentSetupCheck.run(roots: home.userRoots, agents: []).lines
            #expect(empty.first == "agents: not known yet")
            // Installed but unusable, version unknown, sign-in unknown.
            let unusable = AgentStatus(
                agent: .claude, installed: true, usable: false, path: nil, version: nil, loggedIn: nil, loginExpiresAt: nil,
                updateAvailable: nil, latestVersion: nil, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false)
            #expect(AgentSetupCheck.run(roots: home.userRoots, agents: [unusable]).lines.contains("claude: version unknown · does not run · not supported (needs \(ClaudeSession.supportedVersions)) · sign-in unknown"))
        }
    }

    @Test func theCheckUpFindsWhatTheHostCanSee() throws {
        try DoctorHome.with { home in
            try home.write(".codex/hooks.json", """
            {"hooks": {"Stop": [{"hooks": [{"command": "~/.codex/hooks/gone.sh --flag"}, {"command": "~/.codex/hooks/plain.sh"},
              {"command": "node ~/.codex/hooks/a.js"}, {"command": "/usr/bin/true"}, {"command": "~/.ssh/id_rsa"}]}], "Stopp": []}}
            """)
            try home.write(".codex/hooks/plain.sh", "echo plain\n")
            try home.write("code/demo/.mcp.json", "{ not json")
            let report = AgentSetupCheck.run(roots: home.roots, agents: Self.agents)
            #expect(report.problems.map(\.code) == ["hook-file-missing", "hook-not-executable", "unknown-hook-event", "invalid-json", "same-key-in-user-and-project"])
            #expect(report.problems.map(\.text) == [
                "codex hook 0 (Stop) names ~/.codex/hooks/gone.sh, which does not exist",
                "codex hook 1 (Stop) runs ~/.codex/hooks/plain.sh, which is not executable",
                "codex-hooks: unknown hook event \"Stopp\" (an unknown event is not an error: the host's list of events may be out of date)",
                "project-mcp: invalid JSON (line 1, column 4)",
                "\"model\" is set in claude-user-settings and claude-project-settings",
            ])
            #expect(report.lines.contains { $0.hasPrefix("project-mcp: ~/code/demo/.mcp.json · ") && $0.hasSuffix(" · invalid JSON (line 1, column 4)") })
        }
    }

    @Test func otherFlawsAreReportedAndBounded() throws {
        try DoctorHome.with { home in
            // A shape problem, a file too large to read, and the same key in the local settings.
            try home.write(".claude/settings.json", #"{"model": "opus", "hooks": 3, "theme": "dark"}"#)
            try home.write("code/demo/.claude/settings.local.json", #"{"theme": "light", "hooks": {}}"#)
            try home.write(".codex/hooks.json", String(repeating: " ", count: ConfigTarget.maxBytes + 1))
            let report = AgentSetupCheck.run(roots: home.roots, agents: [])
            #expect(report.problems.map(\.code) == ["invalid-config", "same-key-in-user-and-project", "same-key-in-user-and-project"])
            #expect(report.problems.map(\.text) == [
                "claude-user-settings: hooks is not an object",
                "\"model\" is set in claude-user-settings and claude-project-settings",
                "\"theme\" is set in claude-user-settings and claude-project-local-settings",
            ])
            #expect(report.lines.contains("codex-hooks: ~/.codex/hooks.json · too large to read"))
            // A folder where a file should be, a project no file trusts, and one Claude was told not to trust.
            try FileManager.default.createDirectory(atPath: home.project.path + "/.mcp.json.d", withIntermediateDirectories: true)
            try FileManager.default.removeItem(atPath: home.project.path + "/.mcp.json")
            try FileManager.default.moveItem(atPath: home.project.path + "/.mcp.json.d", toPath: home.project.path + "/.mcp.json")
            try home.write(".claude.json", "{\"projects\": {\"\(home.project.path)\": {\"hasTrustDialogAccepted\": false}}}")
            try home.write(".codex/config.toml", "[projects.\"\(home.project.path)\"]\ntrust_level = \"untrusted\"\n")
            let odd = AgentSetupCheck.run(roots: home.roots, agents: []).lines
            #expect(odd.contains("project-mcp: ~/code/demo/.mcp.json · cannot be read"))
            #expect(odd.contains("folder trust: claude not trusted · codex not trusted"))
            try home.write(".claude.json", "{}")
            try home.write(".codex/config.toml", "model = \"x\"\n")
            #expect(AgentSetupCheck.run(roots: home.roots, agents: []).lines.contains("folder trust: claude not recorded · codex not recorded"))
            // Many problems are capped, and the text stays within its bytes.
            let events = (0..<200).map { "\"Event\($0)\": []" }.joined(separator: ",")
            try home.write(".codex/hooks.json", "{\"hooks\": {\(events)}}")
            let many = AgentSetupCheck.run(roots: home.roots, agents: [])
            #expect(many.problems.count == AgentSetupCheck.maxProblems)
            #expect(many.lines.joined(separator: "\n").utf8.count <= AgentSetupCheck.maxBytes)
            #expect(many.lines.last == "… 153 more problems" && many.lines.count(where: { $0.hasPrefix("- ") }) == 50)
            // Long names: fewer problem lines fit, and the last line counts every one left out.
            let keys = (0..<60).map { "\"k\($0) \(String(repeating: "word ", count: 22))\": 1" }.joined(separator: ",")
            try home.write(".claude/settings.json", "{\(keys)}")
            try home.write("code/demo/.claude/settings.json", "{\(keys)}")
            try home.write(".codex/hooks.json", "{}")
            let wide = AgentSetupCheck.run(roots: home.roots, agents: [])
            let listed = wide.lines.count(where: { $0.hasPrefix("- ") })
            #expect(wide.problems.count == 50 && listed > 10 && listed < 50 && wide.lines.last == "… \(60 - listed) more problems")
            #expect(wide.lines.joined(separator: "\n").utf8.count <= AgentSetupCheck.maxBytes)
        }
    }
}
