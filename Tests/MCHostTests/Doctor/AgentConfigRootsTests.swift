import Foundation
import Testing
@testable import MCHost

/// Where the doctor may read: the six config targets, the hook folders, and nothing whose
/// name says it holds a credential.
@Suite struct AgentConfigRootsTests {
    @Test func everyTargetHasItsPath() throws {
        try DoctorHome.with { home in
            let roots = home.roots
            let paths = ConfigTarget.allCases.map { roots.path(of: $0) }
            #expect(paths == [
                home.home.path + "/.claude/settings.json", home.project.path + "/.claude/settings.json",
                home.project.path + "/.claude/settings.local.json", home.home.path + "/.codex/config.toml",
                home.home.path + "/.codex/hooks.json", home.project.path + "/.mcp.json",
            ])
            // A project's targets need a project.
            #expect(ConfigTarget.allCases.map { home.userRoots.path(of: $0) == nil } == [false, true, true, false, false, true])
            #expect(ConfigTarget.allCases.map(\.rawValue) == [
                "claude-user-settings", "claude-project-settings", "claude-project-local-settings", "codex-config", "codex-hooks", "project-mcp",
            ])
            #expect(roots.hookScriptRoots() == [
                home.home.path + "/.codex/hooks", home.home.path + "/.claude/hooks", home.project.path + "/.claude/hooks",
            ])
            #expect(home.userRoots.hookScriptRoots().count == 2)
            #expect(ConfigTarget.allCases.filter(\.isToml) == [.codexConfig])
            #expect(ConfigTarget.allCases.filter(\.isProjectScope) == [.claudeProjectSettings, .claudeProjectLocalSettings, .projectMcp])
            #expect(ConfigTarget.allCases.allSatisfy { !$0.shownKeyPaths.isEmpty })
            // No allowlist shows an environment, a header, an argument or a helper.
            let shown = ConfigTarget.allCases.flatMap(\.shownKeyPaths)
            #expect(shown.allSatisfy { path in !["env", "headers", "args", "apiKeyHelper", "url", "permissions.allow", "permissions.deny", "permissions.ask", "statusLine.command"].contains { path.contains($0) } })
            // Permission rules and the status line's command are never shown as free text: a summary only.
            #expect(ConfigTarget.claudeUserSettings.ruleKeyPaths == ["permissions.allow.*", "permissions.deny.*", "permissions.ask.*"])
            #expect(ConfigTarget.claudeProjectLocalSettings.firstWordKeyPaths == ["statusLine.command"])
            #expect(ConfigTarget.allCases.filter { $0.ruleKeyPaths.isEmpty && $0.firstWordKeyPaths.isEmpty } == [.codexConfig, .codexHooks, .projectMcp])
        }
    }

    @Test func authFilesAndSensitiveNamesAreForbiddenWhateverIsAsked() async throws {
        try await DoctorHome.with { home in
            let roots = home.roots
            for path in ["~/.codex/auth.json", "~/.claude/.credentials.json", "~/.codex/hooks/token.js", "~/.ssh/id_rsa", "/etc/passwd",
                         "~/Library/Keychains/login.keychain-db", "~/.config/gh/hosts.yml", "~/.aws/config", "~/.claude/My-SECRETS.md",
                         "~/.codex/ｔｏｋｅｎ.txt", "~/code/demo/.env", "~/code/demo/.git/config", "~", "~/", "~/.codex/../.ssh/id_rsa",
                         "~/.codex/./hooks.json", "", "~/a\u{0}b", "~/" + String(repeating: "a/", count: 600)] {
                #expect(roots.isForbidden(roots.expand(path) ?? path), "\(path)")
                #expect(roots.read(roots.expand(path) ?? path, maxBytes: 1 << 20) == .failure(.forbidden), "\(path)")
            }
            for path in ["~/.codex/hooks.json", "~/.claude/settings.json", "~/.claude.json", "~/code/demo/.mcp.json",
                         "~/code/demo/.claude/settings.local.json", "~/.codex/hooks/a.js"] {
                #expect(!roots.isForbidden(roots.expand(path) ?? ""), "\(path)")
            }
            // A project's own name never counts, only what lies below it.
            let named = AgentConfigRoots(home: home.home.path, project: home.home.path + "/code/auth-service")
            #expect(!named.isForbidden(home.home.path + "/code/auth-service/.claude/settings.json"))
            #expect(home.userRoots.isForbidden(home.home.path + "/code/auth-service/.claude/settings.json"))
            #expect(await home.call("read_hook_script", ["path": .string("~/.codex/auth.json")]) == .refused("refused: that file is never read"))
        }
    }

    @Test func pathsAreExpandedFromTheHomeAndTheProject() throws {
        try DoctorHome.with { home in
            let roots = home.roots
            #expect(roots.expand("~/x") == home.home.path + "/x")
            #expect(roots.expand("$HOME/x") == home.home.path + "/x" && roots.expand("${HOME}/x") == home.home.path + "/x")
            #expect(roots.expand("$CLAUDE_PROJECT_DIR/x") == home.project.path + "/x")
            #expect(roots.expand("${CLAUDE_PROJECT_DIR}/x") == home.project.path + "/x")
            #expect(roots.expand("./x") == home.project.path + "/x" && roots.expand(".claude/hooks/x") == home.project.path + "/.claude/hooks/x")
            #expect(roots.expand("/abs/x") == "/abs/x" && roots.expand("") == nil && roots.expand("~other/x") == nil)
            #expect(home.userRoots.expand("$CLAUDE_PROJECT_DIR/x") == nil && home.userRoots.expand("x") == nil)
            #expect(roots.expand("$OTHER/x") == nil)
            #expect(roots.tilde(home.home.path + "/.codex/hooks.json") == "~/.codex/hooks.json")
            #expect(roots.tilde("/etc/hosts") == "/etc/hosts" && roots.tilde(home.home.path) == "~")
        }
    }

    @Test func aFileIsReadOnlyWhereItReallyLies() throws {
        try DoctorHome.with { home in
            let roots = home.roots
            let hooks = try #require(roots.path(of: .codexHooks))
            #expect(try roots.read(hooks, maxBytes: 1 << 20).get() == Data(contentsOf: URL(fileURLWithPath: hooks)))
            #expect(roots.read(hooks, maxBytes: 10) == .failure(.tooLarge))
            #expect(roots.read(home.home.path + "/.codex/missing.json", maxBytes: 100) == .failure(.missing))
            #expect(roots.read(home.home.path + "/.codex/hooks", maxBytes: 100) == .failure(.notAFile))
            // A link to a forbidden file is refused where it leads; one out of the home is refused unresolved.
            #expect(roots.read(home.home.path + "/.codex/hooks/link-to-ssh", maxBytes: 100) == .failure(.forbidden))
            try FileManager.default.createSymbolicLink(atPath: home.home.path + "/.codex/hooks/out", withDestinationPath: "/etc/hosts")
            #expect(roots.read(home.home.path + "/.codex/hooks/out", maxBytes: 1 << 20) == .failure(.forbidden))
            // A link inside the home to an ordinary file is followed (dotfile managers do this).
            try home.write("dotfiles/claude-settings.json", "{}")
            try FileManager.default.removeItem(atPath: home.home.path + "/.claude/settings.json")
            try FileManager.default.createSymbolicLink(
                atPath: home.home.path + "/.claude/settings.json", withDestinationPath: home.home.path + "/dotfiles/claude-settings.json")
            #expect(roots.read(.claudeUserSettings) == .success(Data("{}".utf8)))
            #expect(home.userRoots.read(.projectMcp) == .failure(.noProject))
            // A folder swapped for a link after the path was checked is not followed: the file is
            // opened from its root, one component at a time, never through a link.
            try home.write("real/x.json", "{}")
            try home.write("elsewhere/x.json", "{\"FAKESWAPPED\": 1}")
            let swapping = AgentConfigRoots(home: home.home.path, project: nil, mountFlags: { path in
                try? FileManager.default.removeItem(atPath: home.home.path + "/real")
                try? FileManager.default.createSymbolicLink(atPath: home.home.path + "/real", withDestinationPath: home.home.path + "/elsewhere")
                return PathGuard.mountFlags(of: path)
            })
            #expect(swapping.read(home.home.path + "/real/x.json", maxBytes: 100) == .failure(.missing))
            // A network volume is never read.
            let remote = AgentConfigRoots(home: home.home.path, project: nil, mountFlags: { _ in 0 })
            #expect(remote.read(hooks, maxBytes: 1 << 20) == .failure(.network))
            #expect(try roots.file(.codexHooks).get().modified > Date(timeIntervalSinceNow: -3600))
            // A file the user cannot read is as good as missing.
            try home.write(".codex/hooks/locked.sh", "echo x\n", mode: 0o000)
            #expect(roots.read(home.home.path + "/.codex/hooks/locked.sh", maxBytes: 100) == .failure(.missing))
        }
    }

    @Test func rootsAreResolvedOrThereAreNone() throws {
        try DoctorHome.with { home in
            #expect(AgentConfigRoots.resolved(home: home.home.path, project: home.project.path) == home.roots)
            #expect(AgentConfigRoots.resolved(home: home.home.path, project: nil) == home.userRoots)
            #expect(AgentConfigRoots.resolved(home: "", project: nil) == nil)
            #expect(AgentConfigRoots.resolved(home: home.base.path + "/missing", project: nil) == nil)
            // A project that cannot be resolved is no project.
            #expect(AgentConfigRoots.resolved(home: home.home.path, project: home.base.path + "/missing") == home.userRoots)
            // The roots are stored resolved, so a linked home still contains what it holds.
            try FileManager.default.createSymbolicLink(atPath: home.base.path + "/linked", withDestinationPath: home.home.path)
            #expect(AgentConfigRoots.resolved(home: home.base.path + "/linked", project: nil) == home.userRoots)
        }
    }
}
