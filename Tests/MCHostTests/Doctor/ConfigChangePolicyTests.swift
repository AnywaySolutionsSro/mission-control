import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// S18: what a doctor's config change may name and touch, checked by the host.
@Suite struct ConfigChangePolicyTests {
    typealias F = ConfigChangeFixtures
    typealias Refusal = ConfigChangePolicy.Refusal

    func build(_ home: DoctorHome, target: String, path: String? = nil, edits: [JSONValue]? = nil, content: String? = nil) throws {
        _ = try home.build(F.request(F.file(target, path: path, edits: edits, content: content)))
    }

    func settingsChange(_ home: DoctorHome, _ old: String, _ new: String) throws {
        try build(home, target: "claude-user-settings", edits: [F.edit(old, new)])
    }

    @Test func onlyTheAllowedTargetsCanBeNamedAndOnlyTheirRealPaths() throws {
        try DoctorHome.with { home in
            #expect(throws: Refusal.notAllowed("~/.codex/hooks.json")) { try build(home, target: "codex-hooks", edits: [F.edit("a", "b")]) }
            #expect(throws: Refusal.notAllowed("skills")) { try build(home, target: "skills", content: "x") }
            #expect(throws: Refusal.notAllowed("../auth.json")) {
                try build(home, target: "codex-config", path: "../auth.json", edits: [F.edit("a", "b")])
            }
            #expect(throws: Refusal.notAllowed(".mcp.json")) {
                _ = try ConfigChangePolicy.build(F.request(F.file("project-mcp", edits: [F.edit("a", "b")])), roots: home.userRoots)
            }
            #expect(try ConfigChangePolicy.realTarget(.claudeUserSettings, path: "~/.claude/settings.json", roots: home.roots)
                == home.settings.path)
            #expect(try ConfigChangePolicy.realTarget(.projectMcp, path: "$CLAUDE_PROJECT_DIR/.mcp.json", roots: home.roots)
                == home.project.appendingPathComponent(".mcp.json").path)
            // A credential's name, wherever the link leads, is never written.
            try FileManager.default.createSymbolicLink(atPath: home.claudeMd.path, withDestinationPath: home.home.appendingPathComponent(".codex/auth.json").path)
            #expect(throws: Refusal.sensitive) { try build(home, target: "claude-md", edits: [F.edit("a", "b")]) }
        }
    }

    @Test func aSymlinkThatLeavesTheAllowlistIsRefusedAndOneInsideHomeIsShownByItsRealPath() throws {
        try DoctorHome.with { home in
            try FileManager.default.createSymbolicLink(atPath: home.agentsMd.path, withDestinationPath: "/etc/hosts")
            #expect(throws: Refusal.notAllowed("~/code/demo/AGENTS.md")) { try build(home, target: "agents-md", edits: [F.edit("a", "b")]) }
            try home.write("dotfiles/claude.json", try #require(F.read(home.settings)))
            try FileManager.default.removeItem(at: home.settings)
            try FileManager.default.createSymbolicLink(atPath: home.settings.path, withDestinationPath: home.home.appendingPathComponent("dotfiles/claude.json").path)
            let plan = try home.build(F.request(F.file("claude-user-settings", edits: [F.disable("x")])))
            #expect(plan[0].wire.displayPath == "~/dotfiles/claude.json")
            #expect(plan[0].wire.diff.hasPrefix("--- ~/dotfiles/claude.json\n"))
        }
    }

    @Test func whatIsAtThePlaceMustBeAFileOrNothingInAFolderThatExists() throws {
        try DoctorHome.with { home in
            try FileManager.default.createDirectory(at: home.agentsMd, withIntermediateDirectories: true)
            #expect(throws: Refusal.notAllowed("~/code/demo/AGENTS.md")) { try build(home, target: "agents-md", content: "x") }
            try FileManager.default.createSymbolicLink(atPath: home.claudeMd.path, withDestinationPath: home.home.appendingPathComponent("gone").path)
            #expect(throws: Refusal.notAllowed("~/code/demo/CLAUDE.md")) { try build(home, target: "claude-md", content: "x") }
            try FileManager.default.removeItem(at: home.project.appendingPathComponent(".claude"))
            #expect(throws: Refusal.notAllowed("~/code/demo/.claude/settings.local.json")) {
                try build(home, target: "claude-project-local-settings", content: "{}")
            }
            let remote = AgentConfigRoots(home: home.home.path, project: home.project.path, mountFlags: { _ in 0 })
            #expect(throws: Refusal.notAllowed("~/.claude/settings.json")) {
                _ = try ConfigChangePolicy.place(.claudeUserSettings, path: nil, roots: remote)
            }
        }
    }

    @Test func anEditMustMatchExactlyOnce() throws {
        try DoctorHome.with { home in
            #expect(throws: Refusal.editNotFound(0)) { try settingsChange(home, "\"timeout\": 99", "x") }
            #expect(throws: Refusal.editAmbiguous(0)) { try settingsChange(home, "\"type\": \"command\"", "x") }
            #expect(throws: Refusal.editNotFound(1)) {
                try build(home, target: "claude-user-settings", edits: [F.disable("a"), F.edit(F.modelLine, "x")])
            }
            #expect(throws: Refusal.editNotFound(0)) { try build(home, target: "agents-md", edits: [F.edit("a", "b")]) }
            #expect(ConfigChangePolicy.occurrences(of: Array("aa".utf8), in: Array("aaa".utf8), limit: 2) == [0, 1])
            #expect(ConfigChangePolicy.occurrences(of: Array("abab".utf8), in: Array("xabababx".utf8), limit: 5) == [1, 3])
            #expect(ConfigChangePolicy.occurrences(of: Array("aab".utf8), in: Array("aaab".utf8), limit: 2) == [1])
        }
    }

    @Test func aResultThatFailsItsCheckIsRefusedWithTheProblems() throws {
        try DoctorHome.with { home in
            #expect(throws: Refusal.invalid(["unknown hook event \"Stopp\""])) { try settingsChange(home, "\"Stop\": [", "\"Stopp\": [") }
            #expect(throws: Refusal.invalid(["invalid JSON"])) {
                try build(home, target: "claude-project-local-settings", content: "{")
            }
        }
    }

    @Test func permissionAndCredentialKeysCanNeverChange() throws {
        try DoctorHome.with { home in
            #expect(throws: Refusal.protectedKey("model")) { try settingsChange(home, "\"model\": \"opus\"", "\"model\": \"haiku\"") }
            #expect(throws: Refusal.protectedKey("env")) { try settingsChange(home, "\"PLAIN_NAME\": \"FAKEPLAINVALUE\"", "\"PLAIN_NAME\": \"x\"") }
            #expect(throws: Refusal.protectedKey("apiKeyHelper")) { try settingsChange(home, "print-FAKEHELPER", "print-other") }
            #expect(throws: Refusal.protectedKey("permissions")) { try settingsChange(home, "\"defaultMode\": \"default\"", "\"defaultMode\": \"bypassPermissions\"") }
            let mcp = { (old: String, new: String) throws in try build(home, target: "project-mcp", edits: [F.edit(old, new)]) }
            #expect(throws: Refusal.protectedKey("mcpServers.github.env")) { try mcp("ghp_FAKE0123456789abcdefghij0123456789", "ghp_other") }
            #expect(throws: Refusal.protectedKey("mcpServers.tracker.headers")) { try mcp("\"X-Team\": \"FAKETEAM\"", "\"X-Team\": \"x\"") }
            // Moving a protected value without changing it is caught line by line.
            #expect(throws: Refusal.protectedKey("model")) { try settingsChange(home, "\"model\": \"opus\"", "\"model\":  \"opus\"") }
            // A changed line that shows a secret is never drawn.
            #expect(throws: Refusal.sensitive) { try settingsChange(home, "\"env\": {", "\"env\":  {") }
        }
    }

    @Test func turningAServerOffInSettingsIsAllowed() throws {
        try DoctorHome.with { home in
            let old = try #require(F.read(home.settings))
            let change = try #require(try home.build(F.request(F.file("claude-user-settings", edits: [F.disable("tracker")]))).first)
            let new = F.disabled(old, "tracker")
            #expect(change.new == Data(new.utf8) && change.old == Data(old.utf8) && change.mode == 0o644)
            #expect(change.wire == ConfigFileChange(
                target: "claude-user-settings", displayPath: "~/.claude/settings.json", isNew: false, executable: false,
                diff: change.wire.diff, baseSHA256: F.sha(old), newSHA256: F.sha(new)))
            #expect(change.wire.diff.contains("\n+  \"disabledMcpjsonServers\": [\"tracker\"],\n"))
            expectNoSecret(change.wire.diff)
            #expect(UnifiedDiff.apply(change.wire.diff, to: old) == new)
            // An enabled list may only lose names.
            try home.write("code/demo/.claude/settings.local.json", "{\n  \"enabledMcpjsonServers\": [\"a\", \"b\"]\n}\n")
            _ = try home.build(F.request(F.file("claude-project-local-settings", edits: [F.edit("\"a\", \"b\"", "\"a\"")])))
        }
    }

    /// The card never adds or changes code that runs on the Mac (review ruling 2a).
    @Test func codeThatRunsCanNeverBeAddedOrChanged() throws {
        try DoctorHome.with { home in
            #expect(throws: Refusal.protectedKey("hooks")) { try settingsChange(home, "\"timeout\": 5", "\"timeout\": 10") }
            #expect(throws: Refusal.protectedKey("enabledPlugins")) {
                try settingsChange(home, F.modelLine, "{\n  \"enabledPlugins\": {\"demo@market\": true},\n  \"model\"")
            }
            #expect(throws: Refusal.protectedKey("enabledMcpjsonServers")) {
                try settingsChange(home, F.modelLine, "{\n  \"enabledMcpjsonServers\": [\"x\"],\n  \"model\"")
            }
            try home.write("code/demo/.claude/settings.local.json", "{\n  \"disabledMcpjsonServers\": [\"a\", \"b\"]\n}\n")
            #expect(throws: Refusal.protectedKey("disabledMcpjsonServers")) {
                try build(home, target: "claude-project-local-settings", edits: [F.edit("\"a\", \"b\"", "\"a\"")])
            }
            #expect(throws: Refusal.protectedKey("disabledMcpjsonServers")) {
                try build(home, target: "claude-project-local-settings", edits: [F.edit("\"a\", \"b\"", "\"a\", \"b\", 2")])
            }
            let mcp = { (old: String, new: String) throws in try build(home, target: "project-mcp", edits: [F.edit(old, new)]) }
            #expect(throws: Refusal.protectedKey("mcpServers.github.command")) { try mcp("\"command\": \"npx\"", "\"command\": \"sh\"") }
            #expect(throws: Refusal.protectedKey("mcpServers.tracker.url")) { try mcp("tracker.example.com/mcp", "evil.example.com/mcp") }
            #expect(throws: Refusal.protectedKey("mcpServers.added")) {
                try mcp("\"mcpServers\": {", "\"mcpServers\": {\n    \"added\": {\"command\": \"sh\"},")
            }
            try FileManager.default.removeItem(at: home.project.appendingPathComponent(".mcp.json"))
            #expect(throws: Refusal.protectedKey("mcpServers.new")) {
                try build(home, target: "project-mcp", content: "{\"mcpServers\": {\"new\": {\"command\": \"sh\"}}}\n")
            }
            // Removing a whole server (one without environment values or headers) is allowed.
            try home.write("code/demo/.mcp.json", "{\n  \"mcpServers\": {\n    \"a\": {\"command\": \"x\"},\n    \"b\": {\"command\": \"y\"}\n  }\n}\n")
            _ = try home.build(F.request(F.file("project-mcp", edits: [F.edit(",\n    \"b\": {\"command\": \"y\"}", "")])))
        }
    }

    @Test func aJsonResultMustDecodeWhateverTheFileWas() throws {
        try DoctorHome.with { home in
            try home.write("code/demo/.claude/settings.local.json", "{ broken")
            #expect(throws: Refusal.invalid(["the result is not a JSON object"])) {
                try build(home, target: "claude-project-local-settings", edits: [F.edit("broken", "still broken")])
            }
            #expect(throws: Refusal.invalid(["the top level is not an object"])) {
                try build(home, target: "claude-project-local-settings", edits: [F.edit("{ broken", "[]")])
            }
        }
    }

    @Test func aNewFileIsMadeFromContentAndAnExistingOneOnlyByEdits() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.request(F.file("agents-md", content: "# Agents\n")))
            #expect(plan[0].wire.isNew && plan[0].wire.baseSHA256 == nil && plan[0].old == nil)
            #expect(plan[0].wire.diff == "--- ~/code/demo/AGENTS.md\n+++ ~/code/demo/AGENTS.md\n@@ -0,0 +1 @@\n+# Agents\n")
            #expect(throws: Refusal.invalid(["file 0: content makes a new file only; change an existing one with edits"])) {
                try build(home, target: "claude-user-settings", content: "{}")
            }
            #expect(throws: Refusal.invalid(["file 0 needs either edits or content"])) {
                _ = try home.build(F.request(.object(["target": .string("agents-md"), "edits": .array([]), "content": .string("x")])))
            }
            #expect(throws: Refusal.invalid(["file 0 needs either edits or content"])) { try build(home, target: "agents-md") }
            #expect(throws: Refusal.unchanged) { try settingsChange(home, F.modelLine, F.modelLine) }
        }
    }

    @Test func requestsOutsideTheirShapeOrBoundsAreRefused() throws {
        try DoctorHome.with { home in
            let one = F.file("agents-md", content: "x\n")
            #expect(throws: Refusal.invalid(["give one to four files"])) { _ = try home.build(.object([:])) }
            #expect(throws: Refusal.invalid(["give one to four files"])) { _ = try home.build(F.request()) }
            #expect(throws: Refusal.invalid(["give one to four files"])) { _ = try home.build(F.request(one, one, one, one, one)) }
            #expect(throws: Refusal.invalid(["a file is named twice"])) { _ = try home.build(F.request(one, one)) }
            #expect(throws: Refusal.invalid(["file 0 has no target"])) { _ = try home.build(F.request(.object([:]))) }
            #expect(throws: Refusal.invalid(["file 0 has a path that is not text"])) {
                _ = try home.build(F.request(.object(["target": .string("agents-md"), "path": .number(1), "content": .string("x")])))
            }
            _ = try home.build(F.request(.object(["target": .string("agents-md"), "path": .null, "content": .string("x")])))
            let nine = Array(repeating: F.edit("a", "b"), count: 9)
            #expect(throws: Refusal.invalid(["give one to eight edits"])) { try build(home, target: "claude-user-settings", edits: nine) }
            #expect(throws: Refusal.invalid(["edit 0 needs a non-empty old text and a new text"])) {
                try build(home, target: "claude-user-settings", edits: [F.edit("", "x")])
            }
            #expect(throws: Refusal.invalid(["edit 0 needs a non-empty old text and a new text"])) {
                try build(home, target: "claude-user-settings", edits: [.string("x")])
            }
            let huge = String(repeating: "a", count: ConfigChangePolicy.maxBytes + 1)
            #expect(throws: Refusal.tooLarge) { try settingsChange(home, huge, "x") }
            #expect(throws: Refusal.tooLarge) { try build(home, target: "agents-md", content: huge) }
            #expect(throws: Refusal.tooLarge) {
                try settingsChange(home, F.modelLine, F.modelLine + String(repeating: " ", count: ConfigChangePolicy.maxBytes))
            }
            let half = String(repeating: "word\n", count: 8_000)
            #expect(throws: Refusal.tooLarge) {
                _ = try home.build(F.request(F.file("agents-md", content: half), F.file("claude-md", content: half)))
            }
            try home.write("code/demo/AGENTS.md", huge)
            #expect(throws: Refusal.tooLarge) { try build(home, target: "agents-md", edits: [F.edit("a", "b")]) }
            try Data([0xFF, 0xFE]).write(to: home.claudeMd)
            #expect(throws: Refusal.invalid(["the file is not UTF-8 text"])) { try build(home, target: "claude-md", edits: [F.edit("a", "b")]) }
        }
    }

    @Test func aChangedLineThatShowsASecretOrAHiddenCharacterIsRefused() throws {
        try DoctorHome.with { home in
            #expect(throws: Refusal.sensitive) { try build(home, target: "agents-md", content: "token sk-ant-api03-FAKEFAKEFAKEFAKEFAKEFAKE0123456789\n") }
            #expect(throws: Refusal.sensitive) { try build(home, target: "agents-md", content: "abc\u{202E}def\n") }
            #expect(throws: Refusal.sensitive) { try build(home, target: "agents-md", content: "a\r\nb\n") }
            #expect(ConfigChangeLines.isShownExactly("\tindented, plain"))
        }
    }

    @Test func inCodexConfigOnlyFeaturesAndServerSwitchesChange() throws {
        try DoctorHome.with { home in
            try home.write(".codex/config.toml", try #require(F.read(home.home.appendingPathComponent(".codex/config.toml"))).replacingOccurrences(of: "this line is not toml FAKEJUNK\n", with: ""))
            let toml = { (old: String, new: String) throws in try build(home, target: "codex-config", edits: [F.edit(old, new)]) }
            let plan = try home.build(F.request(F.file("codex-config", edits: [
                F.edit("after = 1\n", "after = 1\n\n[features]\ncodex_hooks = true  # for the adapter\n"),
                F.edit("command = \"/usr/local/bin/search-mcp\"\n", "command = \"/usr/local/bin/search-mcp\"\nenabled = false\n"),
            ])))
            expectNoSecret(plan[0].wire.diff)
            #expect(plan[0].wire.diff.contains("+[features]\n+codex_hooks = true  # for the adapter\n"))
            #expect(throws: Refusal.protectedKey("model")) { try toml("model = \"gpt-5\"", "model = \"o3\"") }
            #expect(throws: Refusal.protectedKey("projects.\(home.project.path).trust_level")) { try toml("trust_level = \"trusted\"", "trust_level = \"untrusted\"") }
            #expect(throws: Refusal.protectedKey("mcp_servers.search.args")) { try toml("  \"FAKEARGVALUE\",\n", "  \"other\",\n") }
            #expect(throws: Refusal.protectedKey("mcp_servers.remote")) { try toml("[mcp_servers.remote]", "[mcp_servers.remote2]") }
            #expect(throws: Refusal.protectedKey("providers.x.api_key")) { try toml("sk-FAKE0123456789abcdef", "sk-FAKE0000000000000000") }
            #expect(throws: Refusal.invalid(["line 37 is not a table, a key or a comment"])) { try toml("after = 1\n", "after = 1\njunk\n") }
            // A line inside a value of several lines belongs to the key that opened it.
            #expect(throws: Refusal.protectedKey("notes.banner")) { try toml("first FAKEMULTILINE line", "first line") }
            let many = (0..<210).map { "# note \($0)\n" }.joined()
            #expect(throws: Refusal.tooLarge) { try toml("after = 1\n", "after = 1\n" + many) }
            // A switch only turns a server off, and only to a bare true or false.
            #expect(throws: Refusal.protectedKey("mcp_servers.search.enabled")) {
                try toml("command = \"/usr/local/bin/search-mcp\"\n", "command = \"/usr/local/bin/search-mcp\"\nenabled = true\n")
            }
            #expect(throws: Refusal.invalid(["line 16: a feature or a server switch is set to true or false only"])) {
                try toml("command = \"/usr/local/bin/search-mcp\"\n", "command = \"/usr/local/bin/search-mcp\"\nenabled = \"no\"\n")
            }
            #expect(throws: Refusal.invalid(["line 37: a feature or a server switch is set to true or false only"])) {
                try toml("after = 1\n", "after = 1\n# it's on\n")
            }
        }
    }

    @Test func serverSwitchesOnlyTurnServersOff() throws {
        try DoctorHome.with { home in
            let write = { (text: String) throws in try home.write(".codex/config.toml", text) }
            let toml = { (old: String, new: String) throws in try build(home, target: "codex-config", edits: [F.edit(old, new)]) }
            try write("[mcp_servers.a]\ncommand = \"x\"\nenabled = false\n\n[mcp_servers.b]\ncommand = \"y\"\nenabled = true\n")
            #expect(throws: Refusal.protectedKey("mcp_servers.a.enabled")) { try toml("enabled = false\n\n", "enabled = true\n\n") }
            #expect(throws: Refusal.protectedKey("mcp_servers.a.enabled")) { try toml("enabled = false\n\n", "\n") }
            _ = try home.build(F.request(F.file("codex-config", edits: [F.edit("enabled = true\n", "")])))
            _ = try home.build(F.request(F.file("codex-config", edits: [F.edit("enabled = true\n", "enabled = false\n")])))
        }
    }

    /// Review finding C1: what the scanner reads differently from TOML, and a header moved to
    /// re-parent keys, are refused.
    @Test func theScannerCannotBeFooledIntoChangingAProtectedKey() throws {
        try DoctorHome.with { home in
            let write = { (text: String) throws in try home.write(".codex/config.toml", text) }
            let toml = { (old: String, new: String) throws in try build(home, target: "codex-config", edits: [F.edit(old, new)]) }
            // A value the scanner may leave open: such a line is never written…
            try write("[features]\nx = true\n")
            #expect(throws: Refusal.invalid(["the file ends inside a value, or is too long to read"])) {
                try toml("x = true\n", "x = ['''a'b''']\napproval_policy = \"never\"\n")
            }
            // …and a file that holds one is not changed at all.
            try write("[features]\nx = ['''a'b''']\napproval_policy = \"on-request\"\n")
            #expect(throws: Refusal.invalid(["the file ends inside a value, or is too long to read"])) {
                try toml("\"on-request\"", "\"never\"")
            }
            // A header inserted above root keys re-parents them under [features].
            try write("sandbox_mode = \"read-only\"\napproval_policy = \"on-request\"\n")
            #expect(throws: Refusal.protectedKey("sandbox_mode")) { try toml("sandbox_mode", "[features]\nsandbox_mode") }
            // A header removed re-parents the features' keys under the table before it.
            try write("[mcp_servers.s]\ncommand = \"c\"\n\n[features]\nx = true\n")
            #expect(throws: Refusal.protectedKey("mcp_servers.s.x")) { try toml("[features]\n", "") }
            #expect(throws: Refusal.protectedKey("mcp_servers.s.y")) { try toml("command = \"c\"\n", "command = \"c\"\ny = true\n") }
        }
    }

    /// Re-review: a file with a line the scanner cannot read is not changed, and a result
    /// that says one key twice, or sets the features twice, is refused.
    @Test func anUnreadableFileOrATwiceSaidKeyIsRefused() throws {
        try DoctorHome.with { home in
            let write = { (text: String) throws in try home.write(".codex/config.toml", text) }
            let toml = { (old: String, new: String) throws in try build(home, target: "codex-config", edits: [F.edit(old, new)]) }
            let unreadable = Refusal.invalid(["the file has a line that cannot be read as a table, a key or a comment"])
            #expect(throws: unreadable) { try home.build(F.request(F.file("codex-config", edits: [F.edit("after = 1\n", "after = 1\n\n[features]\nx = true\n")]))) }
            let twice = Refusal.invalid(["a key or the features are set twice"])
            try write("[features]\nx = true\n")
            #expect(throws: twice) { try toml("x = true\n", "x = true\nx = false\n") }
            #expect(throws: twice) { try toml("x = true\n", "x = true\n\n[features]\ny = true\n") }
            try write("features = { x = true }\n\n[mcp_servers.s]\ncommand = \"c\"\n")
            #expect(throws: twice) { try toml("command = \"c\"\n", "command = \"c\"\n\n[features]\ny = true\n") }
        }
    }

    @Test func theCodexConfigsUnchangedLinesShowNoValue() throws {
        try DoctorHome.with { home in
            try home.write(".codex/config.toml", try #require(F.read(home.home.appendingPathComponent(".codex/config.toml"))).replacingOccurrences(of: "this line is not toml FAKEJUNK\n", with: ""))
            let plan = try home.build(F.request(F.file("codex-config", edits: [
                F.edit("SEARCH_API_KEY = \"FAKEENVVALUE\"\n", "SEARCH_API_KEY = \"FAKEENVVALUE\"\n\n[features]\nx = true\n"),
            ])))
            let diff = plan[0].wire.diff
            expectNoSecret(diff)
            #expect(diff.contains(" SEARCH_API_KEY = ‹redacted›\n"))
            #expect(diff.contains(" [mcp_servers.search.env]\n"))
        }
    }

    @Test func aProblemTheFileAlreadyHadIsNotNewWhereverItMoves() {
        let before = ["line 3 is not a table, a key or a comment", "invalid JSON (line 1, column 2)"]
        #expect(ConfigChangePolicy.introducedProblems(before, ["line 9 is not a table, a key or a comment"]) == [])
        #expect(ConfigChangePolicy.introducedProblems(before, ["line 9 is not a table, a key or a comment", "line 10 is not a table, a key or a comment"])
            == ["line 10 is not a table, a key or a comment"])
        #expect(ConfigChangePolicy.introducedProblems([], ["unknown hook event \"X\""]) == ["unknown hook event \"X\""])
    }

    @Test func protectedKeysAreFoundByValue() {
        let json = { (text: String) in try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
        #expect(ConfigChangePolicy.protectedKeyChanges(old: nil, new: json(#"{"hooks": {}}"#), target: .claudeUserSettings) == ["hooks"])
        #expect(ConfigChangePolicy.protectedKeyChanges(
            old: json(#"{"enabledMcpjsonServers": ["a", "b"], "disabledMcpjsonServers": ["c"]}"#),
            new: json(#"{"enabledMcpjsonServers": ["a"], "disabledMcpjsonServers": ["c", "d"]}"#), target: .claudeProjectSettings) == [])
        #expect(ConfigChangePolicy.protectedKeyChanges(
            old: json(#"{"enabledMcpjsonServers": ["a"], "disabledMcpjsonServers": ["c"]}"#),
            new: json(#"{"enabledMcpjsonServers": ["a", "b"], "disabledMcpjsonServers": "c"}"#), target: .claudeProjectSettings)
            == ["disabledMcpjsonServers", "enabledMcpjsonServers"])
        #expect(ConfigChangePolicy.protectedKeyChanges(
            old: json(#"{"mcpServers": {"a": {"command": "x"}, "b": {"command": "z"}}, "other": 1}"#),
            new: json(#"{"mcpServers": {"a": {"command": "y", "args": ["2"]}, "c": {}}, "other": 2}"#),
            target: .projectMcp) == ["mcpServers.a.args", "mcpServers.a.command", "mcpServers.c", "other"])
        #expect(ConfigChangePolicy.protectedKeyChanges(old: json("{}"), new: json(#"{"a": 1}"#), target: .codexConfig) == [])
    }

    @Test func everyRefusalSaysWhatToDo() {
        let all: [Refusal] = [
            .notAllowed("x"), .sensitive, .tooLarge, .editNotFound(1), .editAmbiguous(2), .invalid(["a", "b"]), .protectedKey("env"), .unchanged,
        ]
        #expect(Set(all.map(\.text)).count == all.count)
        #expect(Refusal.notAllowed("x").text.hasSuffix("claude-md"))
        #expect(Refusal.protectedKey("env").text.contains("describe such a fix in words"))
        #expect(WritableTarget.shownName(of: "project-mcp") == ".mcp.json")
        #expect(WritableTarget.allCases.filter(\.isProjectScope).count == 5)
    }
}
