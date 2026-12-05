import AppKit
import MCProtocol
import Testing
@testable import MCUI

struct SlashCommandsTests {
    @Test func eachAgentHasItsOwnUniqueCommands() {
        for agent in [AgentKind.claude, .codex] {
            let names = SlashCommands.all(for: agent).map(\.name)
            #expect(!names.isEmpty)
            #expect(Set(names).count == names.count)
            #expect(names.allSatisfy { !$0.contains(" ") && !$0.hasPrefix("/") })
        }
        #expect(SlashCommands.all(for: .claude).map(\.name).contains("clear"))
        #expect(SlashCommands.all(for: .codex).map(\.name).contains("approvals"))
        #expect(!SlashCommands.all(for: .codex).map(\.name).contains("clear"))
        #expect(SlashCommands.all(for: .unknown).isEmpty)
    }

    @Test func aCommandReadsAsSlashName() {
        let command = SlashCommand("compact", "Summarise")
        #expect(command.id == "compact")
        #expect(command.text == "/compact")
        #expect(command.insertion == "/compact ")
    }

    @Test func onlyASlashAndAWordIsAQuery() {
        #expect(SlashCommands.query(in: "/") == "")
        #expect(SlashCommands.query(in: "/com") == "com")
        #expect(SlashCommands.query(in: "") == nil)
        #expect(SlashCommands.query(in: "fix /com") == nil)
        #expect(SlashCommands.query(in: "/compact now") == nil)
        #expect(SlashCommands.query(in: "/compact\n") == nil)
    }

    @Test func suggestionsRankExactThenPrefixThenContainsThenSummary() {
        let names = { (text: String, agent: AgentKind) in
            SlashSuggestions().items(for: text, agent: agent).map(\.title).map { String($0.dropFirst()) }
        }
        // Exact first, even though "clear" comes first in the list.
        #expect(names("/compact", .claude) == ["compact"])
        // Prefix matches in list order, then names containing it.
        #expect(Array(names("/co", .claude).prefix(4)) == ["compact", "context", "cost", "config"])
        #expect(names("/CO", .claude) == names("/co", .claude))
        #expect(names("/rev", .claude) == ["review", "security-review"])
        // A summary match comes after every name match.
        #expect(names("/token", .claude) == ["cost"])
        #expect(names("/x-nothing", .claude).isEmpty)
        #expect(names("plain text", .claude).isEmpty)
        #expect(names("/app", .codex) == ["approvals"])
        #expect(names("/app", .unknown).isEmpty)
        // A bare slash lists the most used, up to the limit.
        #expect(SlashSuggestions().items(for: "/", agent: .claude).map(\.title)
            == Array(SlashCommands.claude.prefix(SlashCommands.limit)).map(\.text))
    }

    @Test func rankingIsNilForNoMatch() {
        let rank = { SlashCommands.rank(name: "Model", summary: "Choose the model", query: $0) }
        #expect(rank("model") == 0)
        #expect(rank("mo") == 1)
        #expect(rank("de") == 2)
        #expect(rank("choose") == 3)
        #expect(rank("zz") == nil)
    }
}

struct SlashSuggestionsTests {
    let items = SlashSuggestions().items(for: "/co", agent: .claude)

    @Test func arrowsMoveAndWrap() throws {
        let start = SlashSuggestions()
        #expect(start.highlighted(in: items, text: "/co") == 0)
        let down = try #require(start.handle(.down, text: "/co", items: items))
        #expect(down.text == nil)
        #expect(down.state.highlighted(in: items, text: "/co") == 1)
        let up = try #require(down.state.handle(.up, text: "/co", items: items))
        #expect(up.state.highlighted(in: items, text: "/co") == 0)
        let wrapped = try #require(up.state.handle(.up, text: "/co", items: items))
        #expect(wrapped.state.highlighted(in: items, text: "/co") == items.count - 1)
        let around = try #require(wrapped.state.handle(.down, text: "/co", items: items))
        #expect(around.state.highlighted(in: items, text: "/co") == 0)
    }

    @Test func typingResetsTheHighlightAndAShorterListClampsIt() {
        let moved = SlashSuggestions(selection: 3, anchor: "/co")
        #expect(moved.highlighted(in: items, text: "/con") == 0)
        #expect(moved.highlighted(in: Array(items.prefix(2)), text: "/co") == 1)
    }

    @Test func returnAndTabAcceptTheHighlightedCommand() throws {
        let moved = SlashSuggestions(selection: 1, anchor: "/co")
        let tab = try #require(moved.handle(.next, text: "/co", items: items))
        #expect(tab.text == "/context ")
        #expect(tab.state == SlashSuggestions())
        let enter = try #require(moved.handle(.submit, text: "/co", items: items))
        #expect(enter.text == "/context ")
    }

    @Test func returnOnAFullyTypedCommandIsLeftToSend() {
        let exact = SlashSuggestions().items(for: "/clear", agent: .claude)
        #expect(SlashSuggestions().handle(.submit, text: "/clear", items: exact) == nil)
    }

    @Test func escapeClosesUntilTheTextChanges() throws {
        let closed = try #require(SlashSuggestions().handle(.cancel, text: "/co", items: items))
        #expect(closed.text == nil)
        #expect(closed.state.items(for: "/co", agent: .claude).isEmpty)
        #expect(closed.state.items(for: "/com", agent: .claude).map(\.title) == ["/compact", "/pr-comments"])
        let moved = try #require(closed.state.handle(.down, text: "/com", items: items))
        #expect(moved.state.dismissed == "/co")
    }

    /// Tab and → (routed by the key router) accept through `acceptHighlighted`, which only
    /// fills the composer.
    @Test func acceptingTheHighlightedRowOnlyFillsTheText() throws {
        let moved = SlashSuggestions(selection: 1, anchor: "/co")
        let accepted = try #require(moved.acceptHighlighted(in: items, text: "/co"))
        #expect(accepted.text == "/context ")
        #expect(accepted.state == SlashSuggestions())
        #expect(SlashSuggestions().acceptHighlighted(in: [], text: "/co") == nil)
    }

    /// The list comes from the session's catalog when there is one.
    @Test func theListComesFromTheCatalog() {
        let catalog = CommandPaletteTests.claude
        let titles = SlashSuggestions().items(for: "/co", agent: .claude, catalog: catalog).map(\.title)
        #expect(titles == ["/context", "/compact", "/config", "/rewind"])
        #expect(SlashSuggestions().items(for: "/code", agent: .claude, catalog: catalog).map(\.title) == ["/rewind"])
        #expect(SlashSuggestions().items(for: "plain", agent: .claude, catalog: catalog).isEmpty)
    }

    /// The limit applies to commands: agents that rank higher never crowd them out, and
    /// what the limit cuts is counted.
    @Test func theLimitAppliesAfterAgentsAreLeftOut() {
        let catalog = CommandPaletteTests.catalog(
            (0..<9).map { CommandPaletteTests.command("xa\($0)") }, agents: (0..<8).map { "a\($0)" })
        let index = CommandPalette.index(catalog: catalog, agent: .claude)
        let listing = SlashSuggestions().listing(for: "/a", index: index)
        #expect(listing.rows.count == SlashCommands.limit)
        #expect(listing.rows.allSatisfy { $0.title.hasPrefix("/") })
        #expect(listing.hidden == 3)
        #expect(SlashSuggestions(dismissed: "/a").listing(for: "/a", index: index) == .none)
    }

    @MainActor
    @Test func theListingIsRankedOncePerChange() {
        let memo = SuggestionMemo()
        let index = CommandPalette.index(catalog: CommandPaletteTests.claude, agent: .claude)
        let first = memo.listing(SlashSuggestions(), text: "/co", index: index)
        #expect(memo.listing(SlashSuggestions(), text: "/co", index: index) == first)
        let con = memo.listing(SlashSuggestions(), text: "/con", index: index).rows.map(\.title)
        #expect(con == ["/context", "/config", "/compact"])
        let rebuilt = CommandPalette.index(catalog: CommandPaletteTests.catalog([]), agent: .claude)
        #expect(memo.listing(SlashSuggestions(), text: "/con", index: rebuilt) == .none)
        #expect(memo.listing(SlashSuggestions(dismissed: "/con"), text: "/con", index: index) == .none)
    }

    @Test func otherKeysAndAClosedListAreNotHandled() {
        #expect(SlashSuggestions().handle(.previous, text: "/co", items: items) == nil)
        #expect(SlashSuggestions().handle(.newline, text: "/co", items: items) == nil)
        #expect(SlashSuggestions().handle(.down, text: "hi", items: []) == nil)
    }
}

struct EditorCommandTests {
    @Test func selectorsBecomeCommands() {
        let newline = #selector(NSResponder.insertNewline(_:))
        #expect(EditorCommand(newline, shift: false, option: false) == .submit)
        #expect(EditorCommand(newline, shift: true, option: false) == .newline)
        #expect(EditorCommand(newline, shift: false, option: true) == .newline)
        #expect(EditorCommand(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), shift: false, option: true) == .newline)
        #expect(EditorCommand(#selector(NSResponder.insertTab(_:)), shift: false, option: false) == .next)
        #expect(EditorCommand(#selector(NSResponder.insertBacktab(_:)), shift: true, option: false) == .previous)
        #expect(EditorCommand(#selector(NSResponder.moveUp(_:)), shift: false, option: false) == .up)
        #expect(EditorCommand(#selector(NSResponder.moveDown(_:)), shift: false, option: false) == .down)
        #expect(EditorCommand(#selector(NSResponder.moveRight(_:)), shift: false, option: false) == .right)
        #expect(EditorCommand(#selector(NSResponder.cancelOperation(_:)), shift: false, option: false) == .cancel)
        #expect(EditorCommand(#selector(NSResponder.complete(_:)), shift: false, option: false) == .cancel)
        #expect(EditorCommand(#selector(NSResponder.moveLeft(_:)), shift: false, option: false) == nil)
    }
}

extension SlashSuggestions {
    /// The listing over the rows built from `catalog` (or the fallback list), for tests.
    func items(for text: String, agent: AgentKind, catalog: SessionCatalog? = nil) -> [PaletteRow] {
        items(for: text, index: CommandPalette.index(catalog: catalog, agent: agent))
    }
}
