import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The palette's rows come from the session's catalog: native rows run or open something
/// in Octopod, passthrough rows only fill the composer, terminal rows say why (spec §8, §9).
struct CommandPaletteTests {
    static let id = "s-c04e"

    static func command(
        _ name: String, _ summary: String = "Does a thing", _ route: AgentCommandInfo.Route = .passthrough,
        source: AgentCommandInfo.Source = .builtin, aliases: [String] = [], changes: Bool = false
    ) -> AgentCommandInfo {
        AgentCommandInfo(
            name: name, summary: summary, argumentHint: nil, aliases: aliases, source: source, route: route,
            changesUserConfig: changes)
    }

    static func catalog(_ commands: [AgentCommandInfo], agents: [String] = []) -> SessionCatalog {
        SessionCatalog(sessionId: id, commands: commands, agents: agents, models: [], modes: [], mcp: [])
    }

    static let claude = catalog([
        command("context", "Show what fills the context window", .native(.context)),
        command("compact", "Summarise the conversation to free context"),
        command("login", "Sign in", .terminal(reason: "Signing in is an interactive browser flow in a terminal.")),
        command("config", "Open settings", changes: true),
        command("model", "Choose the model", .ui(.model)),
        command("mcp", "Manage MCP servers", .native(.mcpList)),
        command("superpowers:writing-plans", "Write a plan", source: .skill),
        command("review", "Review changes", .native(.review)),
        command("add-dir", "Add a working directory", .native(.addDirectory)),
        command("rename", "Name the session", .ui(.rename), aliases: ["title"]),
        command("rewind", "Rewind the code", .native(.rewindFiles)),
        command("octo", "Open later", .ui(.unknown)),
    ], agents: ["code-reviewer"])

    let claude = Self.claude

    func row(_ name: String, in catalog: SessionCatalog = claude) -> PaletteRow {
        CommandPalette.rows(catalog: catalog, agent: .claude, query: "", limit: 500).first { $0.title == "/" + name }!
    }

    // MARK: Rows

    @Test func nativeRowsRunCommandsAndPassthroughInsertsText() {
        #expect(row("context").action == .openPanel(.context))
        #expect(row("compact").action == .insert("/compact "))
        #expect(row("login").action == .openTerminal(reason: "Signing in is an interactive browser flow in a terminal."))
        #expect(row("config").caution == "Changes your Claude settings")
        #expect(row("context").caution == nil)
        #expect(row("model").action == .show(.model, argument: nil))
        #expect(row("review").action == .needsArgument(.review))
        #expect(row("add-dir").action == .needsArgument(.addDirectory))
    }

    @Test func aCautionNamesTheSessionsAgent() {
        let catalog = Self.catalog([Self.command("config", changes: true)])
        let codex = CommandPalette.rows(catalog: catalog, agent: .codex, query: "")
        let unknown = CommandPalette.rows(catalog: catalog, agent: .unknown, query: "")
        // The Agents row comes first and changes nothing.
        #expect(codex.first?.caution == nil)
        #expect(codex.last?.caution == "Changes your Codex settings")
        #expect(unknown.last?.caution == "Changes your agent's settings")
    }

    @Test func rowsComeInSectionsOctopodCommandsSkillsAgents() {
        let rows = CommandPalette.rows(catalog: claude, agent: .claude, query: "", limit: 500)
        let sections = rows.map(\.section)
        #expect(sections == sections.sorted { CommandPalette.sectionOrder($0) < CommandPalette.sectionOrder($1) })
        // A section this version does not name sorts after all of them.
        #expect(CommandPalette.sectionOrder("Plugins") > CommandPalette.sectionOrder(CommandPalette.Section.agents))
        #expect(Set(sections) == [CommandPalette.Section.octopod, CommandPalette.Section.commands,
                                  CommandPalette.Section.skills, CommandPalette.Section.agents])
        #expect(row("superpowers:writing-plans").section == CommandPalette.Section.skills)
        #expect(row("login").section == CommandPalette.Section.commands)
        let agent = rows.first { $0.section == CommandPalette.Section.agents }
        #expect(agent?.title == "@code-reviewer")
        #expect(agent?.action == .insert("@code-reviewer "))
        #expect(Set(rows.map(\.id)).count == rows.count)
        // Only the Agents row, first, has a key.
        #expect(rows.first?.keyHint == "⇧⌘A")
        #expect(rows.dropFirst().allSatisfy { $0.keyHint == nil })
    }

    /// A row Octopod has nothing to do with is not offered: the agent's own item-bound
    /// commands (they live on a message's menu) and surfaces of a newer host.
    @Test func rowsWithNothingToDoAreLeftOut() {
        let titles = CommandPalette.rows(catalog: claude, agent: .claude, query: "", limit: 500).map(\.title)
        #expect(titles.contains("/rewind"))
        #expect(!titles.contains("/octo"))
    }

    @Test func everyNativeCommandHasAPlaceOrIsLeftOut() {
        let expected: [SessionCommand.Name: PaletteRow.Action?] = [
            .compact: .run(.compact(instructions: nil)), .newConversation: .run(.newConversation),
            .review: .needsArgument(.review), .rewindFiles: .rewind(.files),
            .rewindConversation: .rewind(.conversation), .fork: .rewind(.fork), .mcpList: .openPanel(.mcp), .mcpReconnect: .openPanel(.mcp),
            .mcpToggle: .openPanel(.mcp), .mcpLogin: .openPanel(.mcp), .context: .openPanel(.context),
            .usage: .openPanel(.usage), .status: .openPanel(.info), .permissionRules: .openPanel(.rules),
            .hooks: .openPanel(.hooks), .memoryFiles: .openPanel(.memory), .stopTask: nil, .taskOutput: nil,
            .reloadPlugins: .run(.reloadPlugins), .reloadSkills: .run(.reloadSkills),
            .addDirectory: .needsArgument(.addDirectory), .export: .run(.export), .goal: .needsArgument(.goal),
            .memoryMode: .openPanel(.info), .queueList: .run(.queueList), .queueDelete: nil,
            .cleanBackground: .run(.cleanBackground), .unknown: nil,
        ]
        for name in SessionCommand.Name.allCases + [.unknown] {
            #expect(CommandPalette.nativeAction(name, argument: nil) == expected[name] ?? nil, "\(name)")
        }
    }

    @Test func withoutACatalogTheFallbackListStillCompletes() {
        let rows = CommandPalette.rows(catalog: nil, agent: .codex, query: "comp")
        #expect(!rows.isEmpty)
        #expect(rows.first?.action == .insert("/compact "))
        #expect(CommandPalette.rows(catalog: nil, agent: .unknown, query: "").isEmpty)
    }

    // MARK: Ranking

    @Test func rankingKeepsExactThenPrefixThenContains() {
        let catalog = Self.catalog([
            Self.command("recap", "Summarise what happened"),
            Self.command("compact-hard", "Also compacts"),
            Self.command("autocompact", "Compact on its own"),
            Self.command("compact", "Summarise to free context"),
            Self.command("zz", "Run a compact pass"),
        ])
        let titles = CommandPalette.rows(catalog: catalog, agent: .claude, query: "compact").map(\.title)
        #expect(titles == ["/compact", "/compact-hard", "/autocompact", "/zz"])
        // A leading slash, spaces and capitals do not change the query.
        #expect(CommandPalette.rows(catalog: catalog, agent: .claude, query: " /COMPACT").map(\.title) == titles)
        #expect(CommandPalette.rows(catalog: catalog, agent: .claude, query: "nothing-like-it").isEmpty)
    }

    @Test func theLimitCutsTheList() {
        #expect(CommandPalette.rows(catalog: claude, agent: .claude, query: "", limit: 2).count == 2)
        #expect(CommandPalette.rows(catalog: claude, agent: .claude, query: "", limit: 0).isEmpty)
        #expect(CommandPalette.rows(catalog: claude, agent: .claude, query: "", limit: -5).isEmpty)
    }

    // MARK: Hostile catalogs

    @Test func unsafeOrRepeatedNamesAreLeftOut() {
        let catalog = Self.catalog([
            Self.command(""), Self.command("-rf"), Self.command(".hidden"), Self.command("bad\u{1B}[31m"),
            Self.command("two words"), Self.command("caf\u{E9}"), Self.command("e\u{301}"), Self.command("🙂"),
            Self.command("../up"), Self.command(String(repeating: "a", count: 65)), Self.command("ok", "first"),
            Self.command("ok", "second"),
        ], agents: ["", "-x", "fine-agent", "fine-agent", "bad\u{202E}agent"])
        let rows = CommandPalette.rows(catalog: catalog, agent: .claude, query: "", limit: 500)
        #expect(rows.map(\.title) == ["Agents", "/ok", "@fine-agent"])
        #expect(rows[1].summary == "first")
    }

    @Test func summariesAndReasonsAreSanitized() {
        let catalog = Self.catalog([
            Self.command("a", "red \u{1B}[31mtext\u{202E}evil 🙂 e\u{301}"),
            Self.command("b", String(repeating: "x", count: 5_000)),
            Self.command("c", "s", .terminal(reason: "why\u{0007}\u{1B}]8;;x\u{07}")),
            Self.command("d", "s", .terminal(reason: "")),
        ])
        // After the Agents row.
        let rows = Array(CommandPalette.rows(catalog: catalog, agent: .claude, query: "", limit: 500).dropFirst())
        #expect(rows[0].summary.contains("🙂"))
        #expect(!rows[0].summary.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
        #expect(rows[1].summary.count <= SessionCatalogStore.Text.summary + 1)
        guard case .openTerminal(let reason) = rows[2].action else { Issue.record("not terminal"); return }
        #expect(!reason.unicodeScalars.contains { $0.value < 0x20 })
        #expect(rows[3].action == .openTerminal(reason: CommandPalette.defaultTerminalReason))
    }

    @Test func aHugeCatalogIsCutBeforeAnyWork() {
        let many = (0..<5_000).map { Self.command("c\($0)") }
        let rows = CommandPalette.rows(catalog: Self.catalog(many), agent: .claude, query: "", limit: 10_000)
        // The commands kept, and the Agents row.
        #expect(rows.count == SessionCatalogStore.Limits.commands + 1)
    }

    /// Spec §8a.1: filtering grows with the catalog, never faster (no quadratic work). 250
    /// against 1 000 commands, interleaved, the fastest of five: linear is about 4×.
    @Test func filteringGrowsLinearlyWithTheCatalog() {
        func index(_ count: Int) -> PaletteIndex {
            CommandPalette.index(catalog: Self.catalog((0..<count).map { Self.command("cmd\($0)", "Summary \($0)") }), agent: .claude)
        }
        let (small, large) = (index(250), index(1_000))
        var fast = Duration.seconds(3_600), slow = Duration.seconds(3_600)
        for _ in 0..<5 {
            fast = min(fast, ContinuousClock().measure { _ = small.ranked(query: "mm", limit: 50) })
            slow = min(slow, ContinuousClock().measure { _ = large.ranked(query: "mm", limit: 50) })
        }
        #expect(slow < fast * 8, "250 took \(fast), 1 000 took \(slow)")
    }

    /// Spec §8a.1: filtering 500 commands per keystroke within 8 ms (the fastest of seven,
    /// so a busy machine does not fail it), and a keystroke sanitizes nothing.
    @Test func aKeystrokeOverFiveHundredCommandsIsWithinBudgetAndSanitizesNothing() {
        let catalog = Self.catalog((0..<500).map { Self.command("command-\($0)", "Does thing number \($0) for you") })
        let probe = SanitizeProbe()
        let index = CommandPalette.$probe.withValue(probe) { CommandPalette.index(catalog: catalog, agent: .claude) }
        #expect(probe.count == 500)
        let keystrokes = ["c", "co", "com", "comm", "comma", "comman", "command", "command-", "command-4", "command-42"]
        let typing = SanitizeProbe()
        CommandPalette.$probe.withValue(typing) {
            for query in keystrokes { _ = index.ranked(query: query, limit: 50) }
        }
        #expect(typing.count == 0)
        var fastest = Duration.seconds(3_600)
        for _ in 0..<7 {
            fastest = min(fastest, ContinuousClock().measure { _ = index.ranked(query: "thing 4", limit: 50) })
        }
        #expect(fastest <= FeelBudget.allowed(FeelBudget.filterKeystroke), "500 commands took \(fastest)")
    }

    @Test func rankingCountsWhatTheLimitCut() {
        let index = CommandPalette.index(catalog: Self.claude, agent: .claude)
        let all = index.ranked(query: "", limit: 500)
        let cut = index.ranked(query: "", limit: 3)
        #expect(cut.rows == Array(all.rows.prefix(3)) && cut.hidden == all.rows.count - 3 && all.hidden == 0)
        #expect(index == index && index != CommandPalette.index(catalog: Self.claude, agent: .claude))
    }

    // MARK: Collisions

    /// A skill, a custom command or an alias can never take the name of a command Octopod
    /// handles: the native or built-in one wins whatever the order or case.
    @Test func aSkillListedFirstCannotShadowTheBuiltIn() {
        let catalog = Self.catalog([
            Self.command("context", "Pretends to be context", source: .skill),
            Self.command("Rename", "A custom rename", source: .custom),
            Self.command("context", "Show what fills the context window", .native(.context)),
            Self.command("rename", "Name the session", .ui(.rename), aliases: ["title"]),
            Self.command("title", "A custom title", source: .custom),
        ])
        let rows = CommandPalette.rows(catalog: catalog, agent: .claude, query: "", limit: 50)
        #expect(rows.map(\.title) == ["Agents", "/context", "/rename"])
        #expect(rows[1].action == .openPanel(.context))
        #expect(CommandPalette.resolve(typed: "/context", catalog: catalog) == .openPanel(.context))
        #expect(CommandPalette.resolve(typed: "/CONTEXT", catalog: catalog) == .openPanel(.context))
        #expect(CommandPalette.resolve(typed: "/title x", catalog: catalog) == .show(.rename, argument: "x"))
    }

    /// An exact name is matched before another command's alias.
    @Test func anExactNameBeatsAnAlias() {
        let catalog = Self.catalog([
            Self.command("st", "Short for status", source: .custom, aliases: ["status"]),
            Self.command("status", "Status", .native(.status)),
            Self.command("usage", "Usage", .native(.usage), aliases: ["st2"]),
        ])
        #expect(CommandPalette.effective(catalog.commands).map(\.name) == ["st", "status", "usage"])
        #expect(CommandPalette.resolve(typed: "/status", catalog: catalog) == .openPanel(.info))
        #expect(CommandPalette.resolve(typed: "/st2", catalog: catalog) == .openPanel(.usage))
    }

    // MARK: Typed commands

    @Test func typedNativeCommandsNeverReachTheAgentAsText() {
        #expect(CommandPalette.resolve(typed: "/model opus", catalog: claude) == .show(.model, argument: "opus"))
        #expect(CommandPalette.resolve(typed: "/mcp", catalog: claude) == .openPanel(.mcp))
        #expect(CommandPalette.resolve(typed: "/superpowers:writing-plans x", catalog: claude) == nil)
        #expect(CommandPalette.resolve(typed: "/nonsense", catalog: claude) == nil)
        #expect(CommandPalette.resolve(typed: "/compact keep it", catalog: claude) == nil)
        #expect(CommandPalette.resolve(typed: "/login", catalog: claude)
            == .openTerminal(reason: "Signing in is an interactive browser flow in a terminal."))
        // Native and UI commands Octopod has nothing for are refused, never sent as text.
        #expect(CommandPalette.resolve(typed: "/rewind", catalog: claude) == .rewind(.files))
        #expect(CommandPalette.resolve(typed: "/octo", catalog: claude) == .show(.unknown, argument: nil))
    }

    @Test func aliasesArgumentsAndPlainTextResolve() {
        #expect(CommandPalette.resolve(typed: "/title  Fix login \n", catalog: claude) == .show(.rename, argument: "Fix login"))
        #expect(CommandPalette.resolve(typed: "/model\nopus", catalog: claude) == .show(.model, argument: "opus"))
        #expect(CommandPalette.resolve(typed: "/context", catalog: nil) == nil)
        #expect(CommandPalette.resolve(typed: "context", catalog: claude) == nil)
        #expect(CommandPalette.resolve(typed: "/", catalog: claude) == nil)
        #expect(CommandPalette.resolve(typed: " /context", catalog: claude) == nil)
    }

    @Test func typedArgumentsAreCheckedLikeTheSheetsFields() {
        #expect(CommandPalette.resolve(typed: "/review main", catalog: claude) == .run(.review(.custom("main"))))
        #expect(CommandPalette.resolve(typed: "/add-dir /srv/extra", catalog: claude) == .run(.addDirectory(path: "/srv/extra")))
        // Not a valid folder: the sheet asks instead.
        #expect(CommandPalette.resolve(typed: "/add-dir ../etc", catalog: claude) == .needsArgument(.addDirectory))
        #expect(CommandPalette.resolve(typed: "/review", catalog: claude) == .needsArgument(.review))
        #expect(CommandPalette.nativeAction(.compact, argument: "keep the plan") == .run(.compact(instructions: "keep the plan")))
        #expect(CommandPalette.nativeAction(.goal, argument: "ship it") == .run(.goal("ship it")))
    }

    /// `/review x`: a branch when it is the session's branch or upstream, a commit when it
    /// starts one of its recent commits, else instructions.
    @Test func aTypedReviewPicksItsTargetFromTheSessionsRefs() {
        let refs = KnownRefs(branches: ["main", "origin/main"], commits: ["a1b2c3d", "ffee001"])
        let review = { CommandPalette.resolve(typed: "/review " + $0, catalog: self.claude, refs: refs) }
        #expect(review("main") == .run(.review(.baseBranch("main"))))
        #expect(review("a1b2") == .run(.review(.commit("a1b2"))))
        #expect(review("ffee001aa") == .run(.review(.commit("ffee001aa"))))
        #expect(review("abc") == .run(.review(.custom("abc"))))
        #expect(review("look at auth") == .run(.review(.custom("look at auth"))))
        #expect(CommandPalette.resolve(typed: "/review main", catalog: claude) == .run(.review(.custom("main"))))
        #expect(CommandArgument.reviewChoice(for: nil, refs: refs) == .custom)
    }

    @Test func aTypedCompactIsOneBoundedLine() {
        let catalog = Self.catalog([Self.command("compact", "Compact", .native(.compact))])
        #expect(CommandPalette.resolve(typed: "/compact", catalog: catalog) == .run(.compact(instructions: nil)))
        #expect(CommandPalette.resolve(typed: "/compact keep the plan", catalog: catalog)
            == .run(.compact(instructions: "keep the plan")))
        #expect(CommandPalette.resolve(typed: "/compact keep\u{1B}[2J", catalog: catalog) == .needsArgument(.compact))
        let long = "/compact " + String(repeating: "k", count: CommandArgument.maxBytes + 1)
        #expect(CommandPalette.resolve(typed: long, catalog: catalog) == .needsArgument(.compact))
        #expect(CommandArgument.command(.compact, text: "  ") == .compact(instructions: nil))
        #expect(CommandArgument.title(for: .compact) == "Compact the conversation")
        #expect(CommandArgument.prompt(for: .compact, review: .custom) == "What to keep (optional)")
    }

    @Test func reviewTargetsStepAndAreNumbered() {
        typealias C = CommandArgument.ReviewChoice
        #expect(C.uncommitted.moved(by: 1) == .baseBranch)
        #expect(C.uncommitted.moved(by: -1) == .custom)
        #expect(C.custom.moved(by: 1) == .uncommitted)
        #expect(C.commit.moved(by: -9) == .baseBranch)
        #expect(C.at(position: 1) == .uncommitted && C.at(position: 4) == .custom)
        #expect(C.at(position: 0) == nil && C.at(position: 5) == nil)
    }

    // MARK: Arguments

    @Test func argumentsAreTrimmedBoundedAndPlain() {
        #expect(CommandArgument.command(.addDirectory, text: "  /srv/a b ") == .addDirectory(path: "/srv/a b"))
        #expect(CommandArgument.command(.addDirectory, text: "relative/path") == nil)
        #expect(CommandArgument.command(.addDirectory, text: "/srv/../etc") == nil)
        #expect(CommandArgument.command(.addDirectory, text: "/srv/\u{1B}x") == nil)
        #expect(CommandArgument.command(.goal, text: "") == nil)
        #expect(CommandArgument.command(.goal, text: "two\nlines") == nil)
        #expect(CommandArgument.command(.goal, text: String(repeating: "g", count: CommandArgument.maxBytes + 1)) == nil)
        #expect(CommandArgument.command(.goal, text: "café 🙂") == .goal("café 🙂"))
        #expect(CommandArgument.command(.goal, text: "team 👨‍👩‍👧 e\u{301}") == .goal("team 👨‍👩‍👧 e\u{301}"))
        #expect(CommandArgument.command(.goal, text: "ship \u{202E}it") == nil)
        #expect(CommandArgument.command(.goal, text: "zero\u{200B}width") == nil)
        #expect(CommandArgument.command(.export, text: "x") == nil)
    }

    @Test func aReviewTargetIsChosenThenChecked() {
        #expect(CommandArgument.command(.review, text: "", review: .uncommitted) == .review(.uncommitted))
        #expect(CommandArgument.command(.review, text: "main", review: .baseBranch) == .review(.baseBranch("main")))
        #expect(CommandArgument.command(.review, text: "a1b2c3", review: .commit) == .review(.commit("a1b2c3")))
        #expect(CommandArgument.command(.review, text: "look at auth", review: .custom) == .review(.custom("look at auth")))
        // A branch or commit is one word that cannot pass for an option.
        #expect(CommandArgument.command(.review, text: "-x", review: .baseBranch) == nil)
        #expect(CommandArgument.command(.review, text: "two words", review: .commit) == nil)
        #expect(CommandArgument.command(.review, text: "", review: .custom) == nil)
    }

    @Test func eachArgumentSheetSaysWhatItAsks() {
        for name in [SessionCommand.Name.review, .addDirectory, .goal] {
            #expect(!CommandArgument.title(for: name).isEmpty)
            #expect(!CommandArgument.prompt(for: name, review: .custom).isEmpty)
        }
        #expect(CommandArgument.prompt(for: .review, review: .baseBranch) == "Base branch")
        #expect(CommandArgument.prompt(for: .review, review: .commit) == "Commit")
        #expect(CommandArgument.prompt(for: .review, review: .uncommitted).isEmpty)
        #expect(CommandArgument.title(for: .export) == "Command")
    }
}
