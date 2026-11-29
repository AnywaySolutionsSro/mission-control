import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// `list_suggestions`: what needs the user's attention, for a chat, bounded and cleaned.
@Suite struct SuggestionToolTests {
    static let project = "/p/demo"

    static func item(
        _ kind: Suggestion.Kind, _ title: String, urgency: Suggestion.Urgency = .info, projectPath: String? = nil,
        action: Suggestion.Action = .none
    ) -> Suggestion {
        Suggestion(
            id: Suggestion.id(kind: kind, subject: title), kind: kind, subject: title, projectPath: projectPath, title: title,
            detail: "detail", urgency: urgency, facts: "f", action: action, firstSeen: Date(timeIntervalSince1970: 0))
    }

    /// A context whose feed reads come from `feed`, recording the project each read asked for.
    static func context(
        projectThread: Bool = false, asked: SupervisorLogs.Box<[String?]>? = nil,
        feed: @escaping @Sendable (String?) -> (items: [Suggestion], more: Int)
    ) -> ToolContext {
        var context = ToolContext(kind: .chat, projectPath: projectThread ? project : "", isProjectThread: projectThread)
        context.reads = SupervisorSelfReads(suggestions: { path in
            asked?.withLock { $0.append(path) }
            return feed(path)
        })
        return context
    }

    func call(_ input: [String: String], _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await SupervisorTools.registry.call(
            SuggestionTools.listSuggestions, input: .object(input.mapValues(JSONValue.string)), context: context,
            allowance: &allowance)
    }

    @Test func listSuggestionsIsBoundedAndCleaned() async {
        let items = [
            Self.item(.macOSUpdate, "macOS Sequoia 15.7.2 Security\u{1B}[31m Response\u{202E} is\navailable", urgency: .urgent,
                      action: .openSoftwareUpdate),
            Self.item(.brewFormula, "Update ripgrep", action: .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", "ripgrep"])),
        ]
        let outcome = await call([:], Self.context { _ in (items, 0) })
        guard case .text(let text) = outcome else { Issue.record("\(outcome)"); return }
        #expect(text == "urgent · macOSUpdate · macOS Sequoia 15.7.2 Security Response is available\ninfo · brewFormula · Update ripgrep")
        // No command is ever shown: the card, not the chat, carries it.
        #expect(!text.contains("/opt/homebrew"))
    }

    @Test func theListStopsAtSixKiBAndCountsTheRest() async {
        let long = String(repeating: "x", count: 500)
        let items = (0..<50).map { Self.item(.idea, "\($0) " + long, projectPath: Self.project) }
        let outcome = await call(["scope": "all"], Self.context { _ in (items, 7) })
        guard case .text(let text) = outcome else { Issue.record("\(outcome)"); return }
        #expect(text.utf8.count <= SuggestionTools.maxBytes)
        let lines = text.split(separator: "\n")
        #expect(lines.allSatisfy { $0.utf8.count <= SuggestionTools.maxTitleBytes + 40 })
        let shown = lines.count - 1
        #expect(shown < 50)
        #expect(lines.last == "… and \(50 - shown + 7) more")
    }

    @Test func anEmptyFeedSaysSo() async {
        #expect(await call([:], Self.context { _ in ([], 0) }) == .text("(no suggestions)"))
        #expect(await call([:], Self.context { _ in ([], 3) }) == .text("(no suggestions)\n… and 3 more"))
    }

    @Test func theScopePicksTheProjectAndAProjectThreadReadsOnlyItsOwn() async {
        let asked = SupervisorLogs.Box<[String?]>([])
        let panel = Self.context(asked: asked) { _ in ([], 0) }
        _ = await call([:], panel)
        _ = await call(["scope": "all"], panel)
        #expect(await call(["scope": "project"], panel) == .refused("refused: this conversation is not about one project"))
        let thread = Self.context(projectThread: true, asked: asked) { _ in ([], 0) }
        _ = await call([:], thread)
        _ = await call(["scope": "project"], thread)
        #expect(await call(["scope": "all"], thread) == .refused("refused: a project's conversation lists only its own suggestions"))
        #expect(await call(["scope": "everything"], panel) == .refused("refused: scope is all or project"))
        #expect(asked.withLock { $0 } == [nil, nil, Self.project, Self.project])
    }

    @Test func aProjectThreadNeverShowsAnotherProjectsItem() async {
        let leaked = [Self.item(.idea, "Other project's idea", projectPath: "/p/other"), Self.item(.idea, "Mine", projectPath: Self.project)]
        let outcome = await call([:], Self.context(projectThread: true) { _ in (leaked, 0) })
        #expect(outcome == .text("info · idea · Mine"))
    }

    @Test func theToolIsAReadForChatsInItsOwnGroup() throws {
        let tool = try #require(SupervisorTools.registry.tool(named: SuggestionTools.listSuggestions))
        #expect(tool.isReadOnly && tool.kinds == [.chat] && !tool.needsProject)
        #expect(SuggestionTools.group.tools.map(\.name) == [SuggestionTools.listSuggestions])
        #expect(SupervisorTools.groups.contains { $0.name == "suggestions" })
        #expect(tool.isOffered(in: ToolContext(kind: .chat)))
        #expect(!tool.isOffered(in: ToolContext(kind: .summary)))
    }

    @Test func theDefaultReadsHaveNoFeed() async {
        let feed = await SupervisorSelfReads().suggestions(nil)
        #expect(feed.items.isEmpty && feed.more == 0)
    }
}
