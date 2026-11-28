import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Plain text of an inline run list, and simple views of blocks, for assertions.
enum MD {
    static func text(_ s: AttributedString) -> String { String(s.characters) }

    static func render(_ source: String) -> [MarkdownBlock] { MarkdownRenderer.render(source) }

    static func paragraph(_ block: MarkdownBlock?) -> String? {
        guard case .paragraph(let text) = block else { return nil }
        return Self.text(text)
    }

    static func items(_ block: MarkdownBlock?) -> [String]? {
        switch block {
        case .bulletList(let items), .numberedList(_, let items): return items.map(text)
        default: return nil
        }
    }

    static func markers(_ block: MarkdownBlock?) -> [MarkdownListMarker?] {
        switch block {
        case .bulletList(let items), .numberedList(_, let items):
            return items.map { $0.runs.first?[MarkdownListMarkerKey.self] }
        default: return []
        }
    }

    static func code(_ block: MarkdownBlock?) -> (language: String?, text: String)? {
        guard case .code(let language, let text) = block else { return nil }
        return (language, text)
    }

    static func links(_ blocks: [MarkdownBlock]) -> [String] {
        blocks.flatMap { block in inlines(block).flatMap { string in string.runs.compactMap { $0.link?.absoluteString } } }
    }

    static func hasLink(_ blocks: [MarkdownBlock]) -> Bool {
        blocks.contains { block in
            inlines(block).contains { string in string.runs.contains { $0.link != nil || $0.imageURL != nil } }
        }
    }

    static func inlines(_ block: MarkdownBlock) -> [AttributedString] {
        switch block {
        case .paragraph(let s), .heading(_, let s), .quote(let s): [s]
        case .bulletList(let items), .numberedList(_, let items): items
        case .code, .rule: []
        }
    }

    static func allText(_ blocks: [MarkdownBlock]) -> String {
        blocks.map { block in
            if case .code(_, let text) = block { return text }
            return inlines(block).map(text).joined(separator: "\n")
        }.joined(separator: "\n")
    }
}

struct MarkdownBlockTests {
    @Test func paragraphsSplitOnBlankLinesAndKeepLineBreaks() {
        let blocks = MD.render("First line\n  second line\n\n\nNext **bold** *it* ~~gone~~ `code`")
        #expect(blocks.count == 2)
        #expect(MD.paragraph(blocks[0]) == "First line\nsecond line")
        #expect(MD.paragraph(blocks[1]) == "Next bold it gone code")
        guard case .paragraph(let styled) = blocks[1] else { return }
        let intents = styled.runs.compactMap(\.inlinePresentationIntent)
        #expect(intents == [.stronglyEmphasized, .emphasized, .strikethrough, .code])
        #expect(styled.runs.contains { $0.backgroundColor == Palette.neutralSoft })
    }

    @Test func emptyAndBlankSourcesRenderNothing() {
        #expect(MD.render("").isEmpty)
        #expect(MD.render("  \n\t\n ").isEmpty)
    }

    @Test func atxHeadings() {
        let blocks = MD.render("# One\n## Two ##\n###### Six\n####### seven\n#nospace\n# C#\n# ###\n    # indented")
        #expect(blocks[0] == .heading(level: 1, AttributedString("One")))
        #expect(blocks[1] == .heading(level: 2, AttributedString("Two")))
        #expect(blocks[2] == .heading(level: 6, AttributedString("Six")))
        #expect(MD.paragraph(blocks[3]) == "####### seven\n#nospace")
        #expect(blocks[4] == .heading(level: 1, AttributedString("C#")))
        #expect(blocks[5] == .heading(level: 1, AttributedString("")))
        #expect(MD.paragraph(blocks[6]) == "# indented")
        #expect(blocks.count == 7)
    }

    @Test func headingsInterruptParagraphs() {
        let blocks = MD.render("text\n# Title\nmore")
        #expect(blocks.count == 3)
        #expect(MD.paragraph(blocks[0]) == "text")
    }

    @Test func rules() {
        let blocks = MD.render("a\n---\n* * *\n___\n--\n-*-")
        #expect(blocks[1] == .rule)
        #expect(blocks[2] == .rule)
        #expect(blocks[3] == .rule)
        #expect(MD.paragraph(blocks[4]) == "--\n-*-")
        #expect(blocks.count == 5)
    }

    @Test func blockQuotesFlattenNesting() {
        let blocks = MD.render("> quoted *text*\n>> nested\n> > > deeper\n>\n\nafter")
        #expect(blocks.count == 2)
        guard case .quote(let text) = blocks[0] else { Issue.record("not a quote"); return }
        #expect(MD.text(text) == "quoted text\nnested\ndeeper")
        let deep = MD.render(String(repeating: ">", count: 5_000) + " x")
        guard case .quote(let deepText) = deep.first else { Issue.record("not a quote"); return }
        #expect(MD.text(deepText) == "x")
    }

    @Test func bulletLists() {
        let blocks = MD.render("- one\n* two\n+ three\n  wrapped\nlazy\n\nafter")
        #expect(MD.items(blocks[0]) == ["one", "two", "three\nwrapped\nlazy"])
        #expect(MD.markers(blocks[0]).map { $0?.label } == ["•", "•", "•"])
        #expect(MD.paragraph(blocks[1]) == "after")
    }

    @Test func numberedListsStartAtTheirFirstNumber() {
        let blocks = MD.render("3. three\n9) next\n1. last\n-not a list\n")
        guard case .numberedList(let start, let items) = blocks[0] else { Issue.record("not numbered"); return }
        #expect(start == 3)
        #expect(items.map(MD.text) == ["three", "next", "last\n-not a list"])
        #expect(MD.markers(blocks[0]).map { $0?.label } == ["3.", "4.", "5."])
        #expect(MD.render("1234567890. big").count == 1)
        #expect(MD.paragraph(MD.render("1234567890. big").first) == "1234567890. big")
        #expect(MD.paragraph(MD.render("1.5 percent").first) == "1.5 percent")
    }

    @Test func looseListsContinueAcrossBlankLines() {
        let blocks = MD.render("- a\n\n- b\n\n    continued\n\nparagraph")
        #expect(MD.items(blocks[0]) == ["a", "b\ncontinued"])
        #expect(MD.paragraph(blocks[1]) == "paragraph")
        #expect(MD.items(MD.render("- a\n\n").first) == ["a"])
    }

    @Test func aListOfTheOtherKindStartsANewList() {
        let blocks = MD.render("- a\n1. b\n- c")
        #expect(blocks.count == 3)
        guard case .numberedList(1, _) = blocks[1] else { Issue.record("not numbered"); return }
    }

    @Test func nestedListsCarryDepthAndAreCapped() {
        let source = """
        1. top
           - sub
             - subsub
               - too deep
           2. renumbered
           3. again
        2. second
        - not this list
        """
        let blocks = MD.render(source)
        #expect(MD.items(blocks[0]) == ["top", "sub", "subsub", "too deep", "renumbered", "again", "second"])
        #expect(MD.markers(blocks[0]) == [
            MarkdownListMarker(depth: 0, label: "1."),
            MarkdownListMarker(depth: 1, label: "◦"),
            MarkdownListMarker(depth: 2, label: "◦"),
            MarkdownListMarker(depth: 2, label: "◦"),
            MarkdownListMarker(depth: 1, label: "2."),
            MarkdownListMarker(depth: 1, label: "3."),
            MarkdownListMarker(depth: 0, label: "2."),
        ])
        #expect(MD.items(blocks[1]) == ["not this list"])
    }

    @Test func listsEndAtOtherBlocks() {
        let blocks = MD.render("- a\n# h\n- b\n---\n- c\n```\ncode\n```\n- d\n  ```\n  indented fence\n  ```")
        #expect(blocks.count == 8)
        #expect(MD.code(blocks[5])?.text == "code")
        #expect(MD.code(blocks[7])?.text == "indented fence")
        #expect(MD.items(blocks[6]) == ["d"])
        #expect(MD.items(MD.render("- a\n* * *").first) == ["a"])
    }

    @Test func emptyListItemsFallBackToTheViewsMarker() {
        let blocks = MD.render("-\n- b")
        #expect(MD.items(blocks[0]) == ["", "b"])
        #expect(MD.markers(blocks[0]) == [nil, MarkdownListMarker(depth: 0, label: "•")])
    }

    @Test func fencedCodeKeepsTextVerbatim() {
        let source = "```swift\nlet x = \"**not bold**\"\n    indented\n```\n~~~\n[x](javascript:y)\n~~~~\n````text\n```\nstill code\n````"
        let blocks = MD.render(source)
        #expect(MD.code(blocks[0])?.language == "swift")
        #expect(MD.code(blocks[0])?.text == "let x = \"**not bold**\"\n    indented")
        #expect(MD.code(blocks[1])?.language == nil)
        #expect(MD.code(blocks[1])?.text == "[x](javascript:y)")
        #expect(MD.code(blocks[2])?.text == "```\nstill code")
        #expect(blocks.count == 3)
    }

    @Test func tabsIndentLikeFourSpaces() {
        let blocks = MD.render("- a\n\t- b\n\n```\n\tx\n```")
        #expect(MD.markers(blocks[0]).map { $0?.depth } == [0, 1])
        #expect(MD.code(blocks[1])?.text == "    x")
    }

    @Test func fenceIndentationIsRemovedFromItsLines() {
        let blocks = MD.render("intro\n  ```\n  two\n    four\n zero\n  ```")
        #expect(MD.code(blocks[1])?.text == "two\n  four\nzero")
    }

    @Test func anUnclosedFenceRunsToTheEnd() {
        #expect(MD.code(MD.render("```py\nprint(1)\n\nmore").first)?.text == "print(1)\n\nmore")
        #expect(MD.code(MD.render("```").first)?.text == "")
    }

    @Test func backtickInfoStringsCannotHoldBackticks() {
        #expect(MD.paragraph(MD.render("```inline``` code").first) == "inline code")
        #expect(MD.render("``\nx").count == 1)
    }

    @Test func languagesAreSanitized() {
        #expect(MarkdownLine.language("objective-c extra") == "objective-c")
        #expect(MarkdownLine.language("c++") == "c++")
        #expect(MarkdownLine.language("") == nil)
        #expect(MarkdownLine.language("<script>") == nil)
        #expect(MarkdownLine.language("ünï") == nil)
        #expect(MarkdownLine.language(String(repeating: "a", count: 25)) == nil)
        #expect(MarkdownLine.language(String(repeating: "a", count: 24)) == String(repeating: "a", count: 24))
    }

    @Test func pipeTablesBecomeAlignedCode() {
        let source = """
        | Route | **Score** |
        |:------|------:|
        | /pricing | 31 |
        | /blog |
        | [x](https://e.example) | 1 | extra |

        after
        """
        let blocks = MD.render(source)
        #expect(MD.code(blocks[0])?.language == MarkdownRenderer.tableLanguage)
        let pad = { (text: String, width: Int) in text + String(repeating: " ", count: width - text.count) }
        #expect(MD.code(blocks[0])?.text == [
            pad("Route", 21) + "  Score",
            String(repeating: "─", count: 21) + "  " + String(repeating: "─", count: 5),
            pad("/pricing", 21) + "  31",
            "/blog",
            "x [https://e.example]  1",
        ].joined(separator: "\n"))
        #expect(MD.paragraph(blocks[1]) == "after")
    }

    @Test func tableDelimiterRowsNeedPipesAndDashes() {
        #expect(MarkdownLine.isDelimiterRow("|---|:-:|"))
        #expect(MarkdownLine.isDelimiterRow("--- | ---"))
        #expect(!MarkdownLine.isDelimiterRow("---"))
        #expect(!MarkdownLine.isDelimiterRow("| a | --- |"))
        #expect(!MarkdownLine.isDelimiterRow("| :: |"))
        #expect(MD.paragraph(MD.render("a | b\nc | d").first) == "a | b\nc | d")
    }

    @Test func wideTablesAreCapped() {
        let header = (0..<20).map { "c\($0)" }.joined(separator: " | ")
        let rule = (0..<20).map { _ in "-" }.joined(separator: " | ")
        let row = String(repeating: "w", count: 100) + " | x"
        let text = MD.code(MD.render("\(header)\n\(rule)\n\(row)").first)?.text ?? ""
        let lines = text.split(separator: "\n")
        #expect(lines[0].split(separator: " ", omittingEmptySubsequences: true).count == MarkdownRenderer.Limits.tableColumns)
        #expect(lines[2].hasPrefix(String(repeating: "w", count: MarkdownRenderer.Limits.tableCell - 1) + "…"))
    }
}

struct MarkdownInlineSafetyTests {
    @Test func linksLoseTheirTargetAndShowItWhenItDiffers() {
        let blocks = MD.render("[docs.apple.com](javascript:alert(1)) and [https://ok.example](https://ok.example) <https://auto.example> https://bare.example [me](mailto:me) [a@b.c](mailto:a@b.c)")
        #expect(MD.links(blocks) == ["https://ok.example", "https://auto.example", "https://bare.example"])
        #expect(MD.paragraph(blocks.first) == "docs.apple.com [javascript:alert(1)] and https://ok.example https://auto.example https://bare.example me a@b.c")
        guard case .paragraph(let text) = blocks.first else { return }
        let accent = text.runs.filter { $0.foregroundColor == Palette.accent }
        #expect(accent.allSatisfy { $0.underlineStyle == .single })
        #expect(accent.count >= 4)
    }

    @Test func dataAndFileLinksAreNeutralizedToo() {
        let blocks = MD.render("[click](data:text/html,<script>alert(1)</script>) [notes](file:///etc/passwd) [x](mc://approve)")
        #expect(!MD.hasLink(blocks))
        let text = MD.paragraph(blocks.first) ?? ""
        #expect(text.contains("[data:text/html,"))
        #expect(text.contains("notes [file:///etc/passwd]"))
        #expect(text.contains("x [mc://approve]"))
    }

    /// Live: links in Claude's replies were not clickable. Web links are; bare ones too, without
    /// trailing punctuation; a misleading label still shows the real target.
    @Test func webLinksAreClickable() {
        let blocks = MD.render("See https://dash.cloudflare.com/?to=/:account/x. Or (https://q.example/a), [docs.apple.com](https://evil.example) http://h and https:// alone")
        #expect(MD.links(blocks) == ["https://dash.cloudflare.com/?to=/:account/x", "https://q.example/a", "https://evil.example", "http://h"])
        #expect(MD.paragraph(blocks.first)?.contains("docs.apple.com [https://evil.example]") == true)
        #expect(MarkdownInline.openable(URL(string: "https:///nohost")!) == nil)
        #expect(MarkdownInline.openable(URL(string: "ftp://h")!) == nil)
    }

    @Test func linkTextSpanningStylesIsOneLink() {
        let text = MD.paragraph(MD.render("[**bold** rest](https://x.example)").first)
        #expect(text == "bold rest [https://x.example]")
    }

    @Test func longURLsAreBounded() {
        let url = "https://e.example/" + String(repeating: "a", count: 500)
        let text = MD.paragraph(MD.render("[t](\(url))").first) ?? ""
        #expect(text.count <= 1 + 3 + MarkdownRenderer.Limits.url + 1)
        #expect(text.hasSuffix("…]"))
    }

    @Test func imagesBecomeLabelsAndAreNeverLinks() {
        let blocks = MD.render("![tracker](https://evil.example/p.gif) ![](x.png) [a ![im](z) b](https://q.example)")
        // The image is never a link or fetched; only the web link around it opens.
        #expect(MD.links(blocks) == ["https://q.example"])
        #expect(MD.paragraph(blocks.first)?.hasPrefix("[image: tracker] [image]") == true)
        #expect(MarkdownInline.imageLabel("  ") == "[image]")
        #expect(MarkdownInline.imageLabel("\u{FFFC}") == "[image]")
        #expect(MarkdownInline.imageLabel(" a ") == "[image: a]")
    }

    @Test func rawHTMLStaysLiteralText() {
        let blocks = MD.render("<script>alert(1)</script>\n<div>\n<b>x</b>\n</div>\n<img src=x onerror=y>")
        #expect(MD.paragraph(blocks.first) == "<script>alert(1)</script>\n<div>\n<b>x</b>\n</div>\n<img src=x onerror=y>")
    }

    @Test func extendedAttributesAreNotInterpreted() {
        #expect(MD.paragraph(MD.render("^[x](inflect: true)").first) == "x")
        guard case .paragraph(let text) = MD.render("^[x](inflect: true)").first else { return }
        #expect(text.runs.allSatisfy { $0.inflect == nil })
    }

    @Test func characterReferencesCannotSmuggleHiddenScalars() {
        let text = MD.paragraph(MD.render("a&#x202E;b&#27;[31mc&#8203;d&#0;e &lt;ok&gt;").first) ?? ""
        #expect(text == "abcd\u{FFFD}e <ok>")
    }

    @Test func aParserFailureFallsBackToPlainText() {
        struct Failure: Error {}
        let text = MarkdownInline.render("**x**") { _ in throw Failure() }
        #expect(MD.text(text) == "**x**")
    }

    @Test func runSanitizingKeepsEdgeSpaces() {
        #expect(MarkdownInline.sanitizeRun(" a\u{202E} ") == " a ")
        #expect(MarkdownInline.sanitizeRun("") == "")
        #expect(MarkdownInline.sanitizeRun("\u{1B}[31m") == "")
        let cut = MarkdownInline.sanitizeRun(String(repeating: "y", count: MarkdownRenderer.Limits.inline * 5))
        #expect(cut.hasSuffix("…"))
    }

    @Test func linkMatchingIsExact() {
        #expect(MarkdownInline.matches(" https://a ", "https://a"))
        #expect(MarkdownInline.matches("a@b", "mailto:a@b"))
        #expect(!MarkdownInline.matches("a.example", "https://a.example"))
    }
}

struct MarkdownHostileTests {
    @Test func theHostileFixtureRendersInert() {
        guard case .assistantText(let source) = TimelineFixtures.hostile[1].kind else { Issue.record("fixture"); return }
        let blocks = MD.render(source)
        #expect(!MD.hasLink(blocks))
        let text = MD.allText(blocks)
        #expect(text == "Safe text txt.exe with zerowidthjoiners.\ndocs.apple.com [javascript:alert(1)] and [image: tracker]")
    }

    @Test func escapesAndBidiAreStrippedEverywhere() {
        let source = "# \u{1B}[31mTitle\u{202E}\n\n- \u{1B}]0;pwned\u{07}item\u{2066}\n\n```\u{1B}[8m\n\u{1B}[2Jcode\u{200B}\n```\n> \u{9B}31mquote"
        let blocks = MD.render(source)
        let text = MD.allText(blocks)
        for hidden in ["\u{1B}", "\u{202E}", "\u{2066}", "\u{200B}", "\u{9B}", "\u{07}"] {
            #expect(!text.contains(hidden))
        }
        #expect(text == "Title\nitem\ncode\nquote")
    }

    @Test func aFiftyKilobyteLineIsBounded() {
        let blocks = MD.render(TimelineFixtures.hugeLine)
        #expect(blocks.count == 1)
        let text = MD.paragraph(blocks.first) ?? ""
        #expect(text.count == MarkdownRenderer.Limits.inline)
        #expect(text.hasSuffix("…"))
        let code = MD.code(MD.render("```\n\(TimelineFixtures.hugeLine)\n```").first)?.text ?? ""
        #expect(code.count == MarkdownRenderer.Limits.codeLine)
    }

    @Test func tenThousandParagraphsStopAtTheBlockCap() {
        let source = (0..<10_000).map { "line \($0)" }.joined(separator: "\n\n")
        let blocks = MD.render(source)
        #expect(blocks.count == MarkdownRenderer.Limits.blocks + 1)
        #expect(MD.paragraph(blocks.last) == MarkdownRenderer.truncationNotice)
    }

    @Test func tenThousandCodeLinesAreCapped() {
        let source = "```\n" + (0..<10_000).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n```"
        let text = MD.code(MD.render(source).first)?.text ?? ""
        #expect(text.count <= MarkdownRenderer.Limits.code + MarkdownCodeText.cutLine.count + 1)
        #expect(text.hasSuffix("\n" + MarkdownCodeText.cutLine))
    }

    @Test func tenThousandListItemsAreCapped() {
        let source = (0..<10_000).map { "- item \($0)" }.joined(separator: "\n")
        let items = MD.items(MD.render(source).first) ?? []
        #expect(items.count == MarkdownRenderer.Limits.listItems + 1)
        #expect(items.last == "…")
    }

    @Test func listItemsCountTowardTheBlockCap() {
        let lists = (0..<5).map { list in (0..<150).map { "- \(list).\($0)" }.joined(separator: "\n") }
        let blocks = MD.render(lists.joined(separator: "\n\n# h\n\n"))
        #expect(MD.paragraph(blocks.last) == MarkdownRenderer.truncationNotice)
        #expect(blocks.count == 6)
    }

    @Test func theSourceIsCutAtItsLimit() {
        let source = String(repeating: "word ", count: 40_000)
        let blocks = MD.render(source)
        #expect(MD.allText(blocks).count <= MarkdownRenderer.Limits.inline)
        let many = String(repeating: "```\n" + String(repeating: "x", count: 1_000) + "\n```\n", count: 200)
        let total = MD.render(many).compactMap { MD.code($0)?.text.count }.reduce(0, +)
        #expect(total <= MarkdownRenderer.Limits.sourceBytes)
    }

    @Test func deepInlineNestingIsHarmless() {
        let source = String(repeating: "[", count: 5_000) + String(repeating: "*", count: 5_000) + String(repeating: "`", count: 2_000)
        #expect(MD.render(source).count == 1)
    }

    @Test func codeTruncationAtAnExactBoundary() {
        let full = String(repeating: "a", count: MarkdownRenderer.Limits.codeLine)
        var code = MarkdownCodeText()
        for _ in 0..<16 { code.append(full[...]) }
        let rest = MarkdownRenderer.Limits.code - 16 * (full.count + 1)
        code.append(String(repeating: "b", count: rest)[...])
        code.append("next")
        code.append("ignored")
        let lines = code.text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 19)
        #expect(lines[16] == String(repeating: "b", count: rest)[...])
        #expect(lines[17] == "")
        #expect(lines[18] == MarkdownCodeText.cutLine[...])
    }
}

struct MarkdownCacheTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test func rendersEachSourceOnce() {
        let counter = Counter()
        let cache = MarkdownCache(capacity: 4) { source in
            counter.bump()
            return MarkdownRenderer.render(source)
        }
        let first = cache.blocks(for: "**a**")
        let second = cache.blocks(for: "**a**")
        #expect(first == second)
        #expect(counter.count == 1)
        _ = cache.blocks(for: "b")
        #expect(counter.count == 2)
        #expect(cache.count == 2)
    }

    @Test func evictsTheLeastRecentlyUsed() {
        let counter = Counter()
        let cache = MarkdownCache(capacity: 2) { counter.bump(); return [.paragraph(AttributedString($0))] }
        _ = cache.blocks(for: "a")
        _ = cache.blocks(for: "b")
        _ = cache.blocks(for: "a")
        _ = cache.blocks(for: "c")
        #expect(cache.count == 2)
        #expect(counter.count == 3)
        _ = cache.blocks(for: "a")
        #expect(counter.count == 3)
        _ = cache.blocks(for: "b")
        #expect(counter.count == 4)
    }

    @Test func capacityIsAtLeastOne() {
        let cache = MarkdownCache(capacity: 0)
        #expect(cache.capacity == 1)
        #expect(MarkdownCache().capacity == MarkdownCache.defaultCapacity)
        _ = cache.blocks(for: "x")
        _ = cache.blocks(for: "y")
        #expect(cache.count == 1)
        #expect(MarkdownRenderer.cache.blocks(for: "# shared") == MD.render("# shared"))
    }
}
