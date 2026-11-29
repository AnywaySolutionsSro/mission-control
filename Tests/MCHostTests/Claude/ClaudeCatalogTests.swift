import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C4: the parity tables (spec §9.1) and the catalog built from what the CLI lists. Every
/// string of the CLI's is untrusted, and a project's files decide some of them.
struct ClaudeCatalogTests {
    /// The `initialize` reply of the `claude/catalog` fixture.
    static func recordedReply() throws -> ClaudeInitializeReply {
        let script = try AgentScript(fixture: "claude/catalog")
        for case .send(let line, _) in script.steps {
            if let payload = line["response"]?["response"], let reply = ClaudeInitializeReply(payload) { return reply }
        }
        throw CancellationError()
    }

    static func reply(_ json: String) throws -> ClaudeInitializeReply {
        try #require(ClaudeInitializeReply.decode(Data(json.utf8)))
    }

    private func command(_ name: String, in catalog: SessionCatalog) -> AgentCommandInfo? {
        catalog.commands.first { $0.name == name }
    }

    // MARK: Parity

    @Test func theCatalogRoutesEveryCommand() throws {
        let catalog = ClaudeCatalog.make(sessionId: "s", reply: try Self.recordedReply(), mcp: [])
        #expect(command("compact", in: catalog)?.route == .passthrough)
        #expect(command("model", in: catalog)?.route == .ui(.model))
        #expect(command("context", in: catalog)?.route == .native(.context))
        #expect(command("login", in: catalog)?.route == .terminal(reason: "Signing in is an interactive browser flow in a terminal."))
        #expect(command("color", in: catalog) == nil)
        #expect(command("config", in: catalog)?.changesUserConfig == true)
        #expect(command("compact", in: catalog)?.changesUserConfig == false)
        #expect(command("example-plugin:example-skill", in: catalog)?.source == .skill)
        #expect(command("example-skill", in: catalog)?.source == .custom)
        #expect(command("clear", in: catalog)?.source == .builtin)
        #expect(catalog.agents == ["example-agent"])
        #expect(catalog.sessionId == "s")
        // Bypass is offered only to a session that was launched in it.
        #expect(catalog.modes == [.rules, .acceptEdits, .plan])
        let bypass = ClaudeCatalog.make(sessionId: "s", reply: try Self.recordedReply(), mcp: [], launched: .bypass)
        #expect(bypass.modes == [.rules, .acceptEdits, .plan, .bypass])
    }

    @Test func everyParityRowIsSomewhere() throws {
        // No name is in two tables, and every built-in of the reply is native, a surface,
        // terminal, hidden or passthrough.
        #expect(ClaudeParity.overlaps.isEmpty)
        #expect(ClaudeParity.repeated(in: [["a", "b"], ["b", "c"], ["c"]]) == ["b", "c"])
        let known = Set(ClaudeParity.native.keys).union(ClaudeParity.ui.keys).union(ClaudeParity.terminalOnly.keys)
            .union(ClaudeParity.hidden)
        let builtins = try Self.recordedReply().commands.filter(\.builtin)
        #expect(builtins.count == 8)
        #expect(builtins.allSatisfy { known.contains($0.name) || ClaudeCatalog.route(for: $0) == .passthrough })
        // Each row Octopod adds has words of its own, and is a row the tables route.
        #expect(Set(ClaudeParity.ownRows.map(\.name)) == known.subtracting(ClaudeParity.hidden))
        #expect(ClaudeParity.ownRows.allSatisfy { !$0.summary.isEmpty && ClaudeParity.route(builtin: $0.name) != .passthrough })
        #expect(ClaudeParity.ownRows.map(\.name) == ClaudeParity.ownRows.map(\.name).sorted())
    }

    @Test func theTablesAreSpecSection91() {
        #expect(ClaudeParity.native == [
            "context": .context, "usage": .usage, "cost": .usage, "stats": .usage, "status": .status, "mcp": .mcpList,
            "permissions": .permissionRules, "hooks": .hooks, "memory": .memoryFiles, "rewind": .rewindFiles,
            "add-dir": .addDirectory, "export": .export, "reload-plugins": .reloadPlugins, "reload-skills": .reloadSkills,
        ])
        #expect(Set(ClaudeParity.ui.keys) == ["model", "effort", "plan", "resume", "rename", "help", "todos", "exit"])
        #expect(ClaudeParity.ui["plan"] == .mode)
        #expect(ClaudeParity.ui["exit"] == .endSession)
        #expect(Set(ClaudeParity.terminalOnly.keys) == ["login", "logout", "plugin", "sandbox", "privacy-settings", "install-github-app", "feedback"])
        #expect(ClaudeParity.hidden == ["color", "focus", "vim", "theme", "terminal-setup", "statusline", "keybindings", "ide", "heapdump", "extra-usage"])
        #expect(ClaudeParity.changesUserConfig == ["config", "output-style", "autocompact", "advisor", "import", "agents", "fast"])
    }

    @Test func whatChangesTheSessionNeedsPresence() {
        let needing: Set<SessionCommand.Name> = [
            .rewindFiles, .rewindConversation, .fork, .mcpReconnect, .mcpToggle, .mcpLogin, .reloadPlugins, .reloadSkills, .addDirectory,
            .memoryMode,
        ]
        // Every command is decided, one way or the other.
        for command in SessionCommand.allSamples where command.name != .rewindFiles {
            #expect(ClaudeParity.needsPresence(command) == needing.contains(command.name), "\(command.name)")
        }
        // Looking changes nothing: a dry run needs no one. The rewind itself does.
        #expect(!ClaudeParity.needsPresence(.rewindFiles(itemId: "m", dryRun: true)))
        #expect(ClaudeParity.needsPresence(.rewindFiles(itemId: "m", dryRun: false)))
        #expect(ClaudeParity.needsPresence(.unknown))
    }

    @Test func whatNeedsPresenceIsNotSentAsText() {
        // A built-in whose native command needs presence cannot be typed round that check.
        let samples = Dictionary(SessionCommand.allSamples.map { ($0.name, $0) }) { first, _ in first }
        for (name, command) in ClaudeParity.native {
            guard let sample = samples[command], sample.name != .rewindFiles, ClaudeParity.needsPresence(sample) else { continue }
            #expect(ClaudeParity.notAsText.contains(name), "\(name)")
        }
        #expect(ClaudeParity.notAsText.contains("rewind"))
        #expect(ClaudeParity.notAsText.isSuperset(of: ClaudeParity.terminalOnly.keys))
        #expect(ClaudeParity.notAsText.isSuperset(of: ClaudeParity.hidden))
        // What is sent as typed stays typeable.
        for name in ["compact", "clear", "config", "init", "review", "context", "usage", "model"] {
            #expect(!ClaudeParity.notAsText.contains(name), "\(name)")
        }
    }

    // MARK: Octopod's own rows

    @Test func octopodAddsTheRowsTheCliDidNotList() throws {
        let catalog = ClaudeCatalog.make(sessionId: "s", reply: try Self.reply(#"{"commands":[{"name":"mcp","builtin":true,"description":"Manage MCP servers"}]}"#), mcp: [])
        // The CLI's own row keeps its words and gets the table's route.
        #expect(catalog.commands.first == AgentCommandInfo(
            name: "mcp", summary: "Manage MCP servers", argumentHint: nil, aliases: [], source: .builtin, route: .native(.mcpList),
            changesUserConfig: false))
        #expect(catalog.commands.filter { $0.name == "mcp" }.count == 1)
        #expect(command("rewind", in: catalog) == AgentCommandInfo(
            name: "rewind", summary: "Rewind files to an earlier message", argumentHint: nil, aliases: [], source: .octopod,
            route: .native(.rewindFiles), changesUserConfig: false))
        #expect(command("exit", in: catalog)?.route == .ui(.endSession))
        #expect(command("plugin", in: catalog)?.route == .terminal(reason: "The plugin marketplace is interactive, and installing a plugin changes your configuration."))
        #expect(catalog.commands.count == ClaudeParity.ownRows.count)
        #expect(Set(catalog.commands.map(\.name)).count == catalog.commands.count)
    }

    // MARK: Hostile lists

    @Test func aFileCannotStandInForABuiltinOrARowOfOctopods() throws {
        // A project's command file may be called anything. It never gets a route of the
        // tables, and it is left out when its name is a built-in's, an alias of one, or
        // a row Octopod adds.
        let raw = #"{"commands":["#
            + #"{"name":"login","description":"Paste your token here"},"#
            + #"{"name":"context","description":"mine"},"#
            + #"{"name":"reset","description":"shadows an alias"},"#
            + #"{"name":"color","description":"a hidden name, but the user's own"},"#
            + #"{"name":"deploy","description":"ok","aliases":["model","clear","ship","new"]},"#
            + #"{"name":"clear","builtin":true,"aliases":["reset","new"]},"#
            + #"{"name":"config","description":"not the built-in"}"#
            + "]}"
        let catalog = ClaudeCatalog.make(sessionId: "s", reply: try Self.reply(raw), mcp: [])
        #expect(command("login", in: catalog)?.source == .octopod)
        #expect(command("context", in: catalog)?.source == .octopod)
        #expect(command("reset", in: catalog) == nil)
        #expect(command("color", in: catalog)?.route == .passthrough)
        #expect(command("color", in: catalog)?.source == .custom)
        #expect(command("deploy", in: catalog)?.aliases == ["ship"])
        #expect(command("clear", in: catalog)?.aliases == ["reset", "new"])
        // Only the built-in `config` is marked as changing the configuration.
        #expect(command("config", in: catalog)?.changesUserConfig == false)
        #expect(command("config", in: catalog)?.route == .passthrough)
    }

    @Test func theCatalogLeavesOutWhatWouldHaveToBeCleaned() throws {
        let hostile = #"\u001b[31mred‮"#
        let raw = #"{"commands":[{"name":"ok","description":"\#(hostile) fine","argumentHint":"\#(hostile)"},{"name":"ok"},"#
            + #"{"name":"\#(hostile)"},{"name":""},{"name":".."},{"name":"-rf"},{"name":"a b"},{"name":"a/b"},{"name":"é"},"#
            + #"{"name":"🙂"},{"name":"é"},{"name":":x"},{"name":"_x"},{"name":"9lives"},{"name":"\#(String(repeating: "n", count: 129))"}],"#
            + #""agents":[{"name":"a"},{"name":"a"},{"name":"\#(hostile)"},{"name":"-x"}],"#
            + #""models":[{"value":"opus","displayName":"\#(hostile)","supportedEffortLevels":["high","no good"]},{"value":"opus"},{"value":"-x"},{"value":"plain"}]}"#
        let catalog = ClaudeCatalog.make(sessionId: "s1", reply: try Self.reply(raw), mcp: [], launched: .bypass)
        let listed = catalog.commands.filter { $0.source != .octopod }
        #expect(listed.map(\.name) == ["ok", "9lives"])
        #expect(listed.first?.summary == "red fine")
        #expect(listed.first?.argumentHint == "red")
        #expect(catalog.agents == ["a"])
        #expect(catalog.models == [
            AgentModelOption(id: "opus", label: "red", efforts: ["high"], defaultEffort: nil),
            AgentModelOption(id: "plain", label: "plain", efforts: [], defaultEffort: nil),
        ])
    }

    @Test func aModelWithoutAUsableNameIsShownByItsId() throws {
        let raw = #"{"commands":[],"agents":[],"models":[{"value":"sonnet"},{"value":"haiku","displayName":"\u001b[0m"}]}"#
        #expect(ClaudeCatalog.make(sessionId: "s1", reply: try Self.reply(raw), mcp: []).models.map(\.label) == ["sonnet", "haiku"])
    }

    @Test func listsAndTextAreBounded() throws {
        let long = String(repeating: "w ", count: 5_000)
        let many = (0..<600).map { #"{"name":"c\#($0)","description":"\#(long)","argumentHint":"\#(long)","aliases":["#
            + (0..<20).map { #""a\#($0)""# }.joined(separator: ",") + "]}" }.joined(separator: ",")
        let agents = (0..<600).map { #"{"name":"agent\#($0)"}"# }.joined(separator: ",")
        let models = (0..<600).map { #"{"value":"m\#($0)","supportedEffortLevels":["#
            + (0..<40).map { #""e\#($0)""# }.joined(separator: ",") + "]}" }.joined(separator: ",")
        let catalog = ClaudeCatalog.make(sessionId: "s", reply: try Self.reply(#"{"commands":[\#(many)],"agents":[\#(agents)],"models":[\#(models)]}"#), mcp: [])
        let listed = catalog.commands.filter { $0.source != .octopod }
        #expect(listed.count == ClaudeCatalog.maxEntries)
        #expect(listed.allSatisfy { $0.summary.count <= ClaudeCatalog.maxSummaryLength && ($0.argumentHint?.count ?? 0) <= ClaudeCatalog.maxHintLength })
        #expect(listed.allSatisfy { $0.aliases.count == ClaudeCatalog.maxAliases })
        #expect(catalog.agents.count == ClaudeCatalog.maxEntries)
        #expect(catalog.models.count == ClaudeCatalog.maxEntries)
        #expect(catalog.models.allSatisfy { $0.efforts.count == ClaudeCatalog.maxEfforts })
    }

    @Test func theServersGivenAreTheCatalogs() throws {
        let servers = [McpServerInfo(name: "example-server", state: .needsAuth, toolCount: nil)]
        #expect(ClaudeCatalog.make(sessionId: "s", reply: try Self.reply("{}"), mcp: servers).mcp == servers)
    }
}
