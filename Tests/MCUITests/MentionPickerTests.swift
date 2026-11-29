import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The picker's rows: files from the agent's search first, then agents (Claude) or skills
/// (Codex); only the latest answer counts; host paths are bounded, contained and drawn inert.
struct MentionPickerTests {
    static let id = CommandPaletteTests.id
    static let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    static let claudeCatalog = CommandPaletteTests.catalog(
        [CommandPaletteTests.command("superpowers:writing-plans", source: .skill)],
        agents: ["code-reviewer", "Host-guard", "planner", "bad name", "-dash", "CODE-REVIEWER"])
    static let codexCatalog = CommandPaletteTests.catalog(
        [
            CommandPaletteTests.command("hostfix", source: .skill), CommandPaletteTests.command("compact"),
            CommandPaletteTests.command("lint", source: .skill),
        ],
        agents: ["code-reviewer"])

    static func file(_ path: String, folder: Bool = false) -> FileMatch {
        FileMatch(path: path, isDirectory: folder)
    }

    static func picker(_ agent: AgentKind = .claude, catalog: SessionCatalog? = claudeCatalog) -> MentionPicker {
        MentionPicker(sessionId: id, agent: agent, index: MentionIndex(catalog: catalog, agent: agent))
    }

    /// The picker after typing `query` and the host answering it with `files`.
    static func answered(
        _ query: String, _ files: [FileMatch], agent: AgentKind = .claude, catalog: SessionCatalog? = claudeCatalog
    ) -> MentionPicker {
        let typed = picker(agent, catalog: catalog).typing(query, newId: first).0
        return typed.receiving(requestId: first, items: files, catalog: nil)
    }

    func names(_ picker: MentionPicker) -> [String] {
        picker.rows.map(MentionPicker.insertion(for:))
    }

    // MARK: Typing

    @Test func typingAsksForTheQueryOnce() {
        let (typed, search) = Self.picker().typing("Hos", newId: Self.first)
        #expect(search == .searchFiles(sessionId: Self.id, query: "Hos", requestId: Self.first))
        #expect(typed.requestId == Self.first)
        let (again, none) = typed.typing("Hos", newId: Self.second)
        #expect(none == nil)
        #expect(again == typed)
    }

    /// Claude's agents are listed at once, without the host, filtered by the query; names
    /// that could not go back into the composer, and repeats, are left out.
    @Test func claudeListsItsAgentsAtOnce() {
        #expect(names(Self.picker().typing("", newId: Self.first).0) == ["@code-reviewer", "@Host-guard", "@planner"])
        #expect(names(Self.picker().typing("host", newId: Self.first).0) == ["@Host-guard"])
        #expect(names(Self.picker().typing("zzz", newId: Self.first).0).isEmpty)
    }

    @Test func codexListsItsSkills() {
        let typed = Self.picker(.codex, catalog: Self.codexCatalog).typing("", newId: Self.first).0
        #expect(names(typed) == ["$hostfix", "$lint"])
        #expect(typed.rows.allSatisfy { $0.kind == .skill })
        #expect(Self.picker(.unknown, catalog: Self.codexCatalog).typing("", newId: Self.first).0.rows.isEmpty)
        #expect(Self.picker(.claude, catalog: nil).typing("", newId: Self.first).0.rows.isEmpty)
    }

    /// Files come first, then the agents, filtered by the same query.
    @Test func filesComeBeforeAgents() {
        let picker = Self.answered("host", [Self.file("Sources/MCHost/HostEngine.swift"), Self.file("Sources/MCHost/", folder: true)])
        #expect(names(picker) == ["@Sources/MCHost/HostEngine.swift", "@Sources/MCHost/", "@Host-guard"])
        #expect(picker.rows[0] == Mention(kind: .file, name: "HostEngine.swift", path: "Sources/MCHost/HostEngine.swift"))
    }

    /// While the next answer is on its way, the last one's files that still hold the
    /// query's letters in order stay listed.
    @Test func typingFiltersTheLastAnswer() {
        let picker = Self.answered("s", [Self.file("Sources/A.swift"), Self.file("docs/manual.md"), Self.file("Package.swift")])
        let narrower = picker.typing("swi", newId: Self.second).0
        #expect(names(narrower) == ["@Sources/A.swift", "@Package.swift"])
        #expect(narrower.isSearching)
        #expect(!picker.isSearching)
    }

    // MARK: Answers

    @Test func aStaleAnswerChangesNothing() {
        let typed = Self.picker().typing("Ho", newId: Self.first).0.typing("Hos", newId: Self.second).0
        let late = typed.receiving(requestId: Self.first, items: [Self.file("old.swift")], catalog: nil)
        #expect(late == typed)
        #expect(late.rows == typed.rows)
        let current = typed.receiving(requestId: Self.second, items: [Self.file("Hosts.swift")], catalog: nil)
        #expect(names(current).first == "@Hosts.swift")
    }

    /// A late answer never moves the row the user moved to; without a move, a highlight on an
    /// agent gives way to the best file when the first files arrive.
    @Test func aLateAnswerKeepsTheMovedHighlight() {
        let typed = Self.picker().typing("", newId: Self.first).0.moving(by: 1)
        #expect(typed.rows[typed.selection].name == "Host-guard")
        let answered = typed.receiving(requestId: Self.first, items: [Self.file("a.swift"), Self.file("b.swift")], catalog: nil)
        #expect(answered.rows[answered.selection].name == "Host-guard")
        #expect(answered.hasMoved)
        let unmoved = Self.picker().typing("", newId: Self.first).0
            .receiving(requestId: Self.first, items: [Self.file("a.swift")], catalog: nil)
        #expect(unmoved.selection == 0)
        #expect(unmoved.accepting()?.path == "a.swift")
    }

    /// A highlight on a file stays on it when a later answer still lists it, even unmoved.
    @Test func aLateAnswerKeepsAHighlightedFile() {
        let first = Self.answered("s", [Self.file("Sources/A.swift"), Self.file("b.swift")])
        #expect(first.accepting()?.path == "Sources/A.swift")
        let narrower = first.typing("sw", newId: Self.second).0
        let answered = narrower.receiving(
            requestId: Self.second, items: [Self.file("b.swift"), Self.file("Sources/A.swift")], catalog: nil)
        #expect(answered.accepting()?.path == "Sources/A.swift")
        #expect(answered.selection == 1)
    }

    /// The search ends without an answer (an error, a timeout): the picker stops waiting and
    /// keeps its rows; another request's end changes nothing.
    @Test func aSearchThatEndsStopsTheWait() {
        let typed = Self.picker().typing("pla", newId: Self.first).0
        #expect(typed.isSearching)
        #expect(typed.ending(requestId: Self.second) == typed)
        let ended = typed.ending(requestId: Self.first)
        #expect(!ended.isSearching)
        #expect(ended.rows == typed.rows)
        #expect(ended.ending(requestId: Self.first) == ended)
        #expect(!Self.picker().isSearching)
    }

    /// The row the user moved to went away with the answer: back to the first row.
    @Test func aMovedRowThatGoesBringsTheHighlightBack() {
        let typed = Self.answered("", [Self.file("a.swift"), Self.file("b.swift")]).moving(by: 1)
        let next = typed.typing("a", newId: Self.second).0.moving(by: 0)
        let answered = next.receiving(requestId: Self.second, items: [Self.file("c.swift")], catalog: nil)
        #expect(answered.selection == 0)
        #expect(!answered.hasMoved)
    }

    @Test func aNewCatalogInTheAnswerRebuildsTheAgents() {
        let typed = Self.picker().typing("", newId: Self.first).0
        let catalog = CommandPaletteTests.catalog([], agents: ["designer"])
        let answered = typed.receiving(requestId: Self.first, items: [], catalog: catalog)
        #expect(names(answered) == ["@designer"])
        let other = SessionCatalog(sessionId: "other", commands: [], agents: ["x"], models: [], modes: [], mcp: [])
        #expect(names(typed.receiving(requestId: Self.first, items: [], catalog: other)) == names(typed))
        #expect(names(typed.withIndex(.empty)).isEmpty)
    }

    /// At most 20 rows; agents keep five places when files would fill the list.
    @Test func atMostTwentyRows() {
        let files = (0..<40).map { Self.file("f\($0).swift") }
        let catalog = CommandPaletteTests.catalog([], agents: (0..<8).map { "agent\($0)" })
        let picker = Self.answered("", files, catalog: catalog)
        #expect(picker.rows.count == MentionPicker.rowLimit)
        #expect(picker.rows.filter { $0.kind == .file }.count == 15)
        #expect(picker.rows.filter { $0.kind == .agent }.count == 5)
        let fewFiles = Self.answered("", Array(files.prefix(3)), catalog: catalog)
        #expect(fewFiles.rows.count == 11)
        let noAgents = Self.answered("", files, catalog: nil)
        #expect(noAgents.rows.count == 20)
        #expect(noAgents.rows.allSatisfy { $0.kind == .file })
    }

    /// A picker not typed into yet lists every agent of a new catalog.
    @Test func aNewIndexBeforeTypingListsEverything() {
        let index = MentionIndex(catalog: Self.claudeCatalog, agent: .claude)
        #expect(MentionPicker(sessionId: Self.id, agent: .claude, index: .empty).withIndex(index).rows.count == 3)
    }

    @Test func movingWraps() {
        let picker = Self.picker().typing("", newId: Self.first).0
        #expect(picker.moving(by: -1).selection == 2)
        #expect(picker.moving(by: 1).moving(by: 1).moving(by: 1).selection == 0)
        let empty = Self.picker(.claude, catalog: nil).typing("", newId: Self.first).0
        #expect(empty.moving(by: 1) == empty)
        #expect(empty.accepting() == nil)
        #expect(empty.accepting(at: 3) == nil)
    }

    // MARK: Hostile paths

    /// Paths that could name anything outside the session's folder are never listed.
    @Test func pathsOutsideTheProjectAreNotListed() {
        let hostile = [
            "", "/etc/passwd", "~/secrets", "../up", "a/../b", "a/..", "./a", "a/./b", "a//b", "..", ".",
            "nul\u{0}byte", String(repeating: "a", count: MentionPicker.maxPathBytes + 1),
        ]
        let picker = Self.answered("", hostile.map { Self.file($0) }, catalog: nil)
        #expect(picker.rows.isEmpty)
        #expect(MentionPicker.isContainedPath(String(repeating: "a", count: MentionPicker.maxPathBytes)))
        #expect(!MentionPicker.isContainedPath(".."))
    }

    /// Ordinary odd names are listed and go in exactly as listed: a leading `-`, spaces,
    /// emoji and combining marks.
    @Test func oddButHarmlessNamesAreKeptAsListed() {
        let paths = ["-rf", "my file.txt", "notes/👍.md", "cafe\u{301}.md", "src/", "-rf"]
        let picker = Self.answered("", paths.map { Self.file($0) }, catalog: nil)
        #expect(names(picker) == ["@-rf", "@my file.txt", "@notes/👍.md", "@cafe\u{301}.md", "@src/"])
        #expect(picker.rows.allSatisfy { MentionPicker.isAcceptable($0) })
        #expect(picker.rows.map { MentionPicker.label(for: $0).text } == names(picker))
    }

    /// A name with an RTL override or a control character is listed with them visible and
    /// can't be accepted: what would go into the composer is not what the row shows.
    @Test func hiddenCharactersAreShownAndRefused() throws {
        let picker = Self.answered("", [Self.file("invoice\u{202E}fdp.exe"), Self.file("bell\u{07}.txt")], catalog: nil)
        #expect(picker.rows.count == 2)
        let label = MentionPicker.label(for: picker.rows[0])
        #expect(label.hadHiddenCharacters)
        #expect(label.text == "@invoice\\u{202E}fdp.exe")
        #expect(!label.text.unicodeScalars.contains { $0.value == 0x202E })
        #expect(MentionPicker.label(for: picker.rows[1]).text == "@bell\\u{0007}.txt")
        #expect(picker.accepting() == nil)
        #expect(picker.moving(by: 1).accepting() == nil)
    }

    @Test func aFolderGetsOneTrailingSlashAndDuplicatesGo() {
        let picker = Self.answered("", [Self.file("src", folder: true), Self.file("src/", folder: true), Self.file("src/")], catalog: nil)
        #expect(names(picker) == ["@src/"])
    }

    @Test func onlyTheFirstItemsAreRead() {
        let items = (0..<(MentionPicker.maxItems + 10)).map { Self.file("f\($0)") }
        let rows = MentionPicker.fileRows(items)
        #expect(rows.count == MentionPicker.maxItems)
    }

    @Test func onlyFilesAgentsAndSkillsCanBeAccepted() {
        #expect(!MentionPicker.isAcceptable(Mention(kind: .file, name: "x", path: nil)))
        #expect(!MentionPicker.isAcceptable(Mention(kind: .file, name: "x", path: "/abs")))
        #expect(!MentionPicker.isAcceptable(Mention(kind: .agent, name: "bad name", path: nil)))
        #expect(!MentionPicker.isAcceptable(Mention(kind: .skill, name: "ok", path: "x")))
        #expect(!MentionPicker.isAcceptable(Mention(kind: .image, name: "a.png", path: "a.png")))
        #expect(MentionPicker.isAcceptable(Mention(kind: .app, name: "linear", path: nil)))
        #expect(!MentionPicker.isAcceptable(Mention(kind: .app, name: "bad name", path: nil)))
        #expect(!MentionPicker.isAcceptable(Mention(kind: .unknown, name: "x", path: nil)))
        #expect(MentionPicker.isAcceptable(Mention(kind: .skill, name: "lint", path: nil)))
    }

    @Test func insertionsUseEachAgentsSyntax() {
        #expect(MentionPicker.insertion(for: Mention(kind: .file, name: "a", path: "x/a")) == "@x/a")
        #expect(MentionPicker.insertion(for: Mention(kind: .image, name: "a.png", path: nil)) == "@a.png")
        #expect(MentionPicker.insertion(for: Mention(kind: .agent, name: "planner", path: nil)) == "@planner")
        #expect(MentionPicker.insertion(for: Mention(kind: .skill, name: "lint", path: nil)) == "$lint")
        #expect(MentionPicker.insertion(for: Mention(kind: .app, name: "drive", path: nil)) == "@drive")
    }
}

/// A keystroke only ranks: nothing is folded or sanitized again, and a large answer with a
/// large catalog ranks within the completion budget (spec §8a.1: 8 ms per keystroke).
struct MentionBudgetTests {
    static let files = (0..<MentionPicker.maxItems).map {
        FileMatch(path: "Sources/Module\($0 % 40)/Feature\($0)/Feature\($0)Controller.swift", isDirectory: false)
    }
    static let catalog = CommandPaletteTests.catalog(
        (0..<SessionCatalogStore.Limits.commands).map { CommandPaletteTests.command("skill-\($0)-tool", source: .skill) })
    static let queries = ["f", "fe", "fea", "feat", "featu", "featur", "feature", "feature4", "feature42", "zzz"]

    static func answered() -> MentionPicker {
        MentionPickerTests.answered("", files, agent: .codex, catalog: catalog)
    }

    @Test func aKeystrokePreparesNoString() {
        let building = SanitizeProbe()
        let picker = MentionPicker.$probe.withValue(building) { Self.answered() }
        #expect(building.count == Self.files.count + SessionCatalogStore.Limits.commands)
        let typing = SanitizeProbe()
        MentionPicker.$probe.withValue(typing) {
            var current = picker
            for query in Self.queries {
                current = current.typing(query, newId: UUID()).0
            }
            #expect(current.rows.isEmpty)
        }
        #expect(typing.count == 0)
    }

    /// The fastest of seven runs of a keystroke over 512 files and 1 000 skills, with the
    /// caret at the end of a 20 000-character draft. The bound is the 8 ms budget with ×5
    /// headroom for a loaded test machine; `aKeystrokePreparesNoString` counts the work.
    @Test func aKeystrokeRanksWithinTheBudget() {
        let picker = Self.answered()
        let draft = String(repeating: "word ", count: 4_000) + "@feature4"
        let clock = ContinuousClock()
        var fastest = Duration.seconds(1)
        for run in 0..<7 {
            let elapsed = clock.measure {
                let active = MentionQuery.active(in: draft, caret: draft.utf16.count)
                let ranked = picker.typing(active?.query ?? "", newId: UUID()).0
                #expect(ranked.rows.count == MentionPicker.rowLimit || run > 0)
            }
            fastest = min(fastest, elapsed)
        }
        #expect(fastest <= .milliseconds(40), "a keystroke took \(fastest)")
    }
}
