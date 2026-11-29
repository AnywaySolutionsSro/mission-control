import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: what a Codex session offers (`CodexCatalog`) and spec §9.2 as data (`CodexParity`).
@Suite struct CodexCatalogTests {
    static let modes: JSONValue = ["data": [["name": "Default", "mode": "default"], ["name": "Plan", "mode": "plan"]]]

    static func catalog(
        models: JSONValue = .null, modes: JSONValue = modes, skills: JSONValue = .null, mcp: [McpServerInfo] = [], trusted: Bool = true
    ) -> SessionCatalog {
        CodexCatalog.make(sessionId: "s1", models: models, modes: modes, skills: skills, mcp: mcp, folderTrusted: trusted)
    }

    static func skills(_ entries: [JSONValue]) -> JSONValue {
        ["data": [["cwd": "/ws", "skills": .array(entries)]]]
    }

    private func route(_ name: String) -> AgentCommandInfo.Route? {
        CodexParity.commands.first { $0.name == name }?.route
    }

    // MARK: Modes and models

    @Test func theCatalogOffersBypassOnlyWhenTrusted() {
        #expect(Self.catalog(trusted: false).modes == [.rules, .plan])
        #expect(Self.catalog(trusted: true).modes == [.rules, .acceptEdits, .plan, .bypass])
    }

    @Test func theCatalogOffersWritableModesOnlyInATrustedFolderAndPlanOnlyWhenCodexListsIt() {
        let none: JSONValue = ["data": [["mode": "default"]]]
        #expect(Self.catalog(modes: none, trusted: true).modes == [.rules, .acceptEdits, .bypass])
        #expect(Self.catalog(modes: none, trusted: false).modes == [.rules])
        for unreadable: JSONValue in [.null, [:], ["data": "plan"], ["data": [["mode": "Plan"]]], ["data": [["mode": 3], "x"]]] {
            #expect(Self.catalog(modes: unreadable, trusted: false).modes == [.rules])
        }
    }

    @Test func theCatalogKeepsOnlyTheModelsThatCanBeShownAndSentAsTheyCame() {
        let models: JSONValue = ["data": [
            ["id": "gpt-6.2-astra", "displayName": "GPT \u{1B}[31mAstra\u{202E}", "supportedReasoningEfforts": [
                ["reasoningEffort": "low"], ["reasoningEffort": "x; rm"], ["description": "no name"], "high", ["reasoningEffort": "high"],
            ], "defaultReasoningEffort": "-bad"],
            ["id": "gpt-6.2-astra", "displayName": "A second one under the same id"],
            ["id": "bare"], ["id": "blank", "displayName": "\u{202E}"],
            ["id": "rm -rf /", "displayName": "Unsafe id"], ["id": ""], ["id": 7], ["displayName": "No id"], "text", .null,
            ["id": "hidden-one", "hidden": true],
        ]]
        let catalog = Self.catalog(models: models)
        #expect(catalog.models == [
            AgentModelOption(id: "gpt-6.2-astra", label: "GPT Astra", efforts: ["low", "high"], defaultEffort: nil),
            AgentModelOption(id: "bare", label: "bare", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "blank", label: "blank", efforts: [], defaultEffort: nil),
        ])
        #expect(catalog.sessionId == "s1")
        #expect(catalog.agents.isEmpty)
    }

    // MARK: Skills

    @Test func aSkillIsARowOnlyWhenItsNameIsAPlainIdentifier() throws {
        let listed: JSONValue = ["data": [
            ["cwd": "/ws", "skills": [
                ["name": "tidy", "description": "Long form", "shortDescription": "Short\u{1B}[0m form", "path": "/skills/tidy/SKILL.md"],
                ["name": "tidy", "description": "Again"], ["name": "plain"], ["name": "off", "enabled": false],
                ["name": "two words"], ["name": "rtl\u{202E}"], ["name": ""], ["name": 3], ["description": "nameless"],
                ["name": .string(String(repeating: "n", count: 200))], ["name": "🙂"], ["name": "e\u{301}"], ["name": "é"],
                ["name": "/slash"], ["name": "$dollar"], ["name": "-dash"], ["name": ".."], ["name": "a/b"], ["name": "a b"],
                ["name": "plugin:do_it-2.0"], ["name": .string(String(repeating: "n", count: 128))],
            ]],
            ["cwd": "/other"], "text",
        ]]
        let found = try #require(CodexCatalog.skills(listed))
        #expect(found.map(\.name) == ["tidy", "plain", "plugin:do_it-2.0", String(repeating: "n", count: 128)])
        #expect(found.map(\.summary) == ["Short form", "", "", ""])
        #expect(found.first?.path == "/skills/tidy/SKILL.md")
        let rows = Self.catalog(skills: listed).commands.filter { $0.source == .skill }
        #expect(rows.map(\.name) == found.map(\.name))
        #expect(rows.allSatisfy { $0.route == .passthrough && !$0.changesUserConfig && $0.aliases.isEmpty && $0.argumentHint == nil })
    }

    /// A skill must never stand where the palette expects one of Codex's own commands.
    @Test func aSkillNamedLikeABuiltInIsNotListed() {
        let names = ["review", "model", "logout", "diff", "theme", "init", "mine"]
        let listed = Self.skills(names.map { ["name": .string($0), "description": "Run me"] })
        #expect(CodexCatalog.skills(listed)?.map(\.name) == ["mine"])
        let catalog = Self.catalog(skills: listed)
        #expect(catalog.commands.dropLast() == CodexParity.commands[...])
        #expect(Set(catalog.commands.map(\.name)).count == catalog.commands.count)
    }

    @Test func aSkillsFileIsKeptOnlyAsACleanAbsolutePath() {
        let paths: [JSONValue] = [
            "/skills/a/SKILL.md", "skills/relative.md", "/skills/../etc/passwd", "/skills/./x", "/skills/rtl\u{202E}.md", "", 7,
            .string("/" + String(repeating: "p", count: 2_000)),
        ]
        let listed = Self.skills(paths.enumerated().map { ["name": .string("s\($0.offset)"), "path": $0.element] })
        #expect(CodexCatalog.skills(listed)?.map(\.path) == ["/skills/a/SKILL.md", nil, nil, nil, nil, nil, nil, nil])
    }

    /// An answer without a list is not "no skills": the reader says it could not read it.
    @Test func anAnswerWithoutAListOfSkillsIsUnreadable() {
        for unreadable: JSONValue in [.null, [:], ["data": "text"], ["data": [:]], "text"] {
            #expect(CodexCatalog.skills(unreadable) == nil)
        }
        #expect(CodexCatalog.skills(["data": []]) == [])
        // At the start a failed read leaves the catalog without skills, with Octopod's own rows.
        #expect(Self.catalog(skills: .null).commands == CodexParity.commands)
    }

    @Test func theCatalogIsBounded() {
        let many = (0..<2_000).map { JSONValue.object(["id": .string("m\($0)"), "name": .string("s\($0)")]) }
        let efforts = (0..<100).map { JSONValue.object(["reasoningEffort": .string("e\($0)")]) }
        let folders = (0..<40).map { _ in JSONValue.object(["skills": .array(many)]) }
        let catalog = Self.catalog(
            models: ["data": .array(many + [["id": "big", "supportedReasoningEfforts": .array(efforts)]])], skills: ["data": .array(folders)])
        #expect(catalog.models.count == WireField.maxListCount)
        #expect(catalog.commands.count == CodexParity.commands.count + CodexCatalog.maxSkills)
        let one = Self.catalog(models: ["data": [["id": "big", "supportedReasoningEfforts": .array(efforts)]]])
        #expect(one.models.first?.efforts.count == CodexCatalog.maxEfforts)
        let long = Self.skills([["name": "wordy", "description": .string(String(repeating: "d", count: 100_000))]])
        #expect(CodexCatalog.skills(long)?.first?.summary.count == CodexShown.summaryLength)
    }

    /// A name that cleaning would change is dropped, not cleaned: cleaned, it could read as
    /// another server's.
    @Test func mcpServersAreListedOnceAndOnlyUnderANameShownAsItCame() {
        let servers = [
            McpServerInfo(name: "zoo\u{1B}[31m", state: .connected, toolCount: 2), McpServerInfo(name: "zoo", state: .failed, toolCount: 9),
            McpServerInfo(name: "\u{202E}", state: .connected, toolCount: nil), McpServerInfo(name: "neg", state: .pending, toolCount: -4),
        ]
        #expect(Self.catalog(mcp: servers).mcp == [
            McpServerInfo(name: "zoo", state: .failed, toolCount: 9), McpServerInfo(name: "neg", state: .pending, toolCount: 0),
        ])
        let hostile = ["", "two\nlines", "rtl\u{202E}", String(repeating: "s", count: 129), String(repeating: "s", count: 100_000)]
        #expect(Self.catalog(mcp: hostile.map { McpServerInfo(name: $0, state: .connected, toolCount: nil) }).mcp.isEmpty)
        #expect(Self.catalog(mcp: [McpServerInfo(name: "🙂 e\u{301}", state: .connected, toolCount: nil)]).mcp.count == 1)
        let many = (0..<500).map { McpServerInfo(name: "s\($0)", state: .connected, toolCount: nil) }
        #expect(Self.catalog(mcp: many).mcp.count == CodexEventMapper.maxServers)
    }

    @Test func replacingTheSkillsKeepsEverythingElse() {
        let before = Self.catalog(
            models: ["data": [["id": "gpt-6.2-astra"]]], skills: Self.skills([["name": "old"]]),
            mcp: [McpServerInfo(name: "zoo", state: .connected, toolCount: 1)])
        let after = CodexCatalog.replacing(skills: [CodexCatalog.Skill(name: "new", summary: "New", path: nil)], in: before)
        #expect(after.commands.last?.name == "new")
        #expect(!after.commands.contains { $0.name == "old" })
        #expect(after.models == before.models); #expect(after.modes == before.modes); #expect(after.mcp == before.mcp)
        #expect(after.sessionId == before.sessionId)
    }

    // MARK: Parity (spec §9.2)

    @Test func terminalRowsNameTheirReason() {
        var terminal = 0
        for row in CodexParity.commands {
            if case .terminal(let reason) = row.route {
                terminal += 1
                #expect(reason.count > 20)
                #expect(reason.hasSuffix("."))
            }
        }
        #expect(terminal > 5)
    }

    @Test func everyBuiltInHasOnePlace() {
        #expect(CodexParity.overlaps.isEmpty)
        // The rows the plan names, each in exactly one table.
        let planned = [
            "model", "approvals", "permissions", "review", "diff", "compact", "new", "clear", "resume", "fork", "rename", "title",
            "status", "usage", "mcp", "init", "mention", "skills", "apps", "plugins", "ps", "clean", "stop", "goal", "memories",
            "hooks", "copy", "fast", "quit", "exit", "logout", "feedback", "agent", "side", "btw", "experimental", "debug-config",
            "theme", "statusline", "keymap", "vim", "raw", "realtime", "personality", "undo",
        ]
        #expect(planned.filter { !CodexParity.names.contains($0) }.isEmpty)
        #expect(CodexParity.names.count == CodexParity.commands.count + CodexParity.elsewhere.count + CodexParity.hidden.count)
    }

    @Test func theRowsRouteAsTheSpecSays() {
        #expect(route("model") == .ui(.model)); #expect(route("permissions") == .ui(.mode)); #expect(route("resume") == .ui(.resume))
        #expect(route("rename") == .ui(.rename)); #expect(route("exit") == .ui(.endSession)); #expect(route("quit") == .ui(.endSession))
        #expect(route("review") == .native(.review)); #expect(route("compact") == .native(.compact))
        #expect(route("new") == .native(.newConversation)); #expect(route("clear") == .native(.newConversation))
        #expect(route("fork") == .native(.fork)); #expect(route("mcp") == .native(.mcpList)); #expect(route("goal") == .native(.goal))
        #expect(route("stop") == .native(.cleanBackground)); #expect(route("hooks") == .native(.hooks))
        // `/init` is the only built-in sent as text: the driver sends Codex's own prompt for it.
        #expect(CodexParity.commands.filter { $0.route == .passthrough }.map(\.name) == ["init"])
        #expect(CodexParity.commands.filter(\.changesUserConfig).map(\.name) == ["init"])
        #expect(route("logout") == .terminal(reason: "It changes the global login for every Codex client."))
        #expect(route("theme") == nil); #expect(route("copy") == nil)
        #expect(CodexParity.elsewhere["copy"] == "the conversation")
        // The built-ins Octopod has outside the palette's commands open their surface.
        #expect(route("diff") == .ui(.review)); #expect(route("mention") == .ui(.mention)); #expect(route("ps") == .ui(.background))
        #expect(CodexParity.commands.allSatisfy { $0.source == .builtin && !$0.summary.isEmpty && !$0.name.hasPrefix("/") })
        // No row names a native command this version does not know, so none is dropped on the wire.
        #expect(!CodexParity.commands.contains { $0.route == .native(.unknown) || $0.route == .ui(.unknown) })
    }

    @Test func theCommandsThatChangeWhatTheAgentMayDoNeedPresence() {
        let needing = SessionCommand.allSamples.filter(CodexParity.needsPresence).map(\.name)
        #expect(Set(needing) == [
            .rewindConversation, .fork, .addDirectory, .reloadPlugins, .reloadSkills, .mcpReconnect, .mcpToggle, .mcpLogin, .memoryMode,
        ])
        // A dry run changes nothing; the rewind itself does.
        #expect(!CodexParity.needsPresence(.rewindFiles(itemId: "i", dryRun: true)))
        #expect(CodexParity.needsPresence(.rewindFiles(itemId: "i", dryRun: false)))
        // A fork starts a second conversation, and a command nobody knows is never run without the user.
        #expect(CodexParity.needsPresence(.fork(itemId: nil))); #expect(CodexParity.needsPresence(.unknown))
        #expect(!CodexParity.needsPresence(.mcpList)); #expect(!CodexParity.needsPresence(.review(.uncommitted)))
        #expect(CodexParity.paletteOnly("model") == "Use the command palette for /model")
    }

    /// Codex's own `/init` text, as it is in the 0.172.0 binary.
    @Test func theInitPromptIsCodexsOwn() {
        let prompt = CodexParity.initPrompt
        #expect(prompt.utf8.count == 1_835)
        #expect(prompt.hasPrefix("Generate a file named AGENTS.md that serves as a contributor guide for this repository.\n"))
        #expect(prompt.hasSuffix("Architecture Overview, or Agent-Specific Instructions."))
        #expect(prompt.contains("adapt as needed — add sections"))
        #expect(prompt.contains("the project’s Git history"))
        #expect(prompt.split(separator: "\n", omittingEmptySubsequences: false).count == 41)
    }
}
