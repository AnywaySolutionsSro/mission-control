import Foundation
import Testing
@testable import MCUI

/// `StreamingMarkdown` against the renderer it must agree with, and the work it saves.
struct StreamingMarkdownTests {
    typealias MD = MarkdownRenderer

    /// Sources that exercise every block kind and every way a block ends.
    static let samples: [String] = [
        MarkdownSamples.reply,
        "# Title\n\nFirst paragraph.\n\nSecond paragraph grows\n\n```swift\nlet a = 1\n```\nafter the fence\n",
        "\n\n  \n# Leading blank lines\ntext right under\n## Next\n---\nrule above\n***\n",
        "- one\n- two\n\n- three after a blank\n\n  continued, indented\n\nnot a list\n\n1. first\n2) second\n- other kind\n",
        "1. a\n   - nested\n     - deeper\n       - deepest\n2. b\n\n\n\npara\n- list right after a paragraph\n> quote\n> more\nlazy\n",
        "| a | b |\n|---|:-:|\n| 1 | 2 |\nno pipe ends it\n\n| not | a table\n\n|x|\n|-|\n",
        "~~~\nfence ``` inside\n~~~\n```` four\n```\nstill code\n````\n    indented four\n\ttabbed\tline\n",
        "Windows\r\nline breaks\r\n\r\n- a\r\n- b\r\n\r\nend",
        "safe \u{1B}[31mred\u{1B}[0m text\n\nnext \u{1B}]0;title\u{07}\n\nlast \u{1B}",
        "é\u{301}\u{301}\u{301} zero\u{200B}width\n\n\u{202E}rtl\u{202C} 👩‍👩‍👧 emoji\n\nline\u{2028}separator\n\nnext\u{85}line\n\nend",
        "#######\n######\n# \n-\n--\n---\n1\n1.\n1. x\n>\n```\n",
        "para\n\n\n\n\n```\nopen fence never closes\n\n# not a heading\n- not a list",
    ]

    /// Every prefix of `source`, one scalar longer each time, through one renderer.
    static func prefixes(of source: String) -> [String] {
        var prefixes: [String] = []
        var scalars = String.UnicodeScalarView()
        for scalar in source.unicodeScalars {
            scalars.append(scalar)
            prefixes.append(String(scalars))
        }
        return prefixes
    }

    @Test(arguments: samples.indices)
    func everyPrefixRendersAsTheWholeRendererDoes(_ sample: Int) {
        var streaming = StreamingMarkdown()
        for prefix in Self.prefixes(of: Self.samples[sample]) {
            let blocks = streaming.update(prefix).blocks
            #expect(blocks == MD.render(prefix), "prefix of \(prefix.unicodeScalars.count) scalars")
            #expect(streaming.closedCount <= blocks.count)
        }
    }

    /// Chunks of uneven size, as a host sends them: the same blocks at every step.
    @Test func unevenChunksRenderAsTheWholeRendererDoes() {
        let source = Self.samples.joined(separator: "\n\n")
        let scalars = Array(source.unicodeScalars)
        var streaming = StreamingMarkdown()
        var seed: UInt64 = 42
        var end = 0
        while end < scalars.count {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            end = min(scalars.count, end + 1 + Int(seed >> 33) % 90)
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[..<end])
            let prefix = String(view)
            #expect(streaming.update(prefix).blocks == MD.render(prefix), "\(end) scalars")
        }
    }

    @Test func onlyTheTailBlockIsParsedAgain() {
        var streaming = StreamingMarkdown()
        _ = streaming.update("# Title\n\nFirst paragraph.\n\nSecond par")
        #expect(streaming.closedCount == 2)
        #expect(streaming.update("# Title\n\nFirst paragraph.\n\nSecond paragraph grows").reparsed == 1)
        // The closed paragraph once, and the new block.
        #expect(streaming.update("# Title\n\nFirst paragraph.\n\nSecond paragraph grows\n\n```swift\nlet a").reparsed == 2)
        #expect(streaming.closedCount == 3)
    }

    @Test func anOpenCodeFenceDoesNotRestyleEarlierBlocks() {
        var streaming = StreamingMarkdown()
        var text = "# Title\n\nFirst paragraph.\n\n```swift\nlet a = 1"
        let before = streaming.update(text)
        let generation = streaming.generation
        #expect(streaming.closedCount == 2)
        for line in 2...40 {
            text += "\nlet a\(line) = \(line)"
            let update = streaming.update(text)
            // Only the fence: the two blocks before it are the ones made at the start.
            #expect(update.reparsed == 1)
            #expect(Array(update.blocks.prefix(2)) == Array(before.blocks.prefix(2)))
        }
        #expect(streaming.generation == generation)
        #expect(streaming.closedCount == 2)
    }

    /// The bytes read per update follow the open block, not the reply: the same small
    /// number after 20 paragraphs and after 300.
    @Test func theBytesParsedDoNotGrowWithTheReply() {
        var streaming = StreamingMarkdown()
        var text = ""
        var parsedAt: [Int: Int] = [:]
        for paragraph in 1...300 {
            text += "Paragraph \(String(format: "%03d", paragraph)) says a little about the grid and its tiles.\n\n"
            #expect(streaming.update(text).reparsed <= 2)
            parsedAt[paragraph] = streaming.lastParsedBytes
        }
        #expect(text.utf8.count > 15_000)
        #expect(parsedAt[300] == parsedAt[20])
        #expect((parsedAt[300] ?? .max) < 200)
        #expect(streaming.closedCount == 299)
        #expect(streaming.update(text + "The open one grows").reparsed == 2)
    }

    @Test func theSameTextCostsNothing() {
        var streaming = StreamingMarkdown()
        #expect(streaming.update("").blocks.isEmpty)
        let first = streaming.update("one\n\ntwo")
        #expect(first.reparsed == 2)
        let again = streaming.update("one\n\ntwo")
        #expect(again.reparsed == 0 && again.blocks == first.blocks)
    }

    @Test func aRewrittenReplyStartsOver() {
        var streaming = StreamingMarkdown()
        _ = streaming.update("# One\n\nfirst\n\nsecond")
        let generation = streaming.generation
        #expect(streaming.closedCount == 2)
        let rewritten = streaming.update("# Other\n\nfirst\n\nsecond")
        #expect(rewritten.blocks == MD.render("# Other\n\nfirst\n\nsecond"))
        #expect(rewritten.reparsed == 3)
        #expect(streaming.generation != generation)
        // Shorter text is not a continuation either.
        #expect(streaming.update("# Other").blocks == MD.render("# Other"))
        #expect(streaming.closedCount == 0)
    }

    /// An escape introducer may still swallow what follows it, so nothing after it closes;
    /// the blocks stay those of the whole renderer.
    @Test func textWithAnEscapeIntroducerStopsClosingBlocks() {
        var streaming = StreamingMarkdown()
        var text = "one\n\ntwo\n\nthree "
        _ = streaming.update(text)
        let closed = streaming.closedCount
        #expect(closed == 2)
        text += "\u{1B}]0;"
        for paragraph in 0..<5 {
            text += "more \(paragraph)\n\n"
            #expect(streaming.update(text).blocks == MD.render(text))
        }
        #expect(streaming.closedCount == closed)
        text += "\u{07}done"
        #expect(streaming.update(text).blocks == MD.render(text))
    }

    @Test func pastTheBlockLimitNothingMoreIsParsed() {
        var streaming = StreamingMarkdown()
        var text = (0..<MD.Limits.blocks).map { "p\($0)" }.joined(separator: "\n\n")
        #expect(streaming.update(text).blocks == MD.render(text))
        text += "\n\nover the limit\n\nand more"
        let capped = streaming.update(text)
        #expect(capped.blocks == MD.render(text))
        #expect(capped.blocks.last == .paragraph(MarkdownInline.muted(MD.truncationNotice)))
        text += "\n\nstill more"
        let after = streaming.update(text)
        #expect(after.reparsed == 0)
        #expect(after.blocks == MD.render(text))
    }

    /// The limit reached inside a list: the list's items count, and the notice follows.
    @Test func aListThatFillsTheLimitTruncatesAsTheRendererDoes() {
        var streaming = StreamingMarkdown()
        var text = ""
        for chunk in 0..<6 {
            text += (0..<100).map { "- item \(chunk)-\($0)" }.joined(separator: "\n") + "\n\nbetween \(chunk)\n\n"
            #expect(streaming.update(text).blocks == MD.render(text), "chunk \(chunk)")
        }
    }

    @Test func aSourcePastTheSizeLimitIsRenderedWhole() {
        var streaming = StreamingMarkdown()
        let paragraph = String(repeating: "word ", count: 200) + "\n\n"
        var text = String(repeating: paragraph, count: 64)
        #expect(text.utf8.count < MD.Limits.sourceBytes)
        #expect(streaming.update(text).blocks == MD.render(text))
        #expect(streaming.closedCount > 0)
        text += String(repeating: paragraph, count: 4)
        #expect(text.utf8.count > MD.Limits.sourceBytes)
        let whole = streaming.update(text)
        #expect(whole.blocks == MD.render(text))
        #expect(whole.reparsed == whole.blocks.count)
        #expect(streaming.closedCount == 0)
        #expect(streaming.lastParsedBytes == MD.Limits.sourceBytes)
        // Back under the limit (a rewritten reply): parsed from the start again.
        let short = "short again\n\nand open"
        #expect(streaming.update(short).blocks == MD.render(short))
        #expect(streaming.closedCount == 1)
    }

    // MARK: Generated documents

    /// Lines a reply is made of, every block kind and the awkward ones among them.
    static let fragments: [String] = [
        "", "", "", "Plain prose that goes on for a while.", "more of the same paragraph", "# Heading", "## Sub ##", "####### seven",
        "- item", "- item two", "  - nested", "    continued line", "* star", "+ plus", "1. one", "2) two", "10. ten", "-", "1.",
        "> quote", ">> deeper", ">", "```", "```swift", "~~~", "````", "let a = 1", "    indented", "\ttabbed", "---", "***", "_ _ _",
        "| a | b |", "|---|---|", "| 1 | 2 |", "a | b", "**bold** and `code` and [link](https://example.com)", "é\u{301}\u{301}\u{301}x",
        "zero\u{200B}width", "\u{202E}rtl", "👩‍👩‍👧 family", "trailing spaces   ", "   leading spaces", "<b>html</b>", "\\# escaped",
    ]

    /// Fragments that take the incremental path away (escape introducers, other line breaks).
    static let hostileFragments: [String] = [
        "red \u{1B}[31mtext\u{1B}[0m", "title \u{1B}]0;x", "bell \u{07} here", "carriage\rreturn", "form\u{0C}feed", "next\u{85}line",
        "separator\u{2028}here", "c1 \u{9B}31m", "nul\u{0}",
    ]

    struct Generator {
        var seed: UInt64

        mutating func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % bound
        }

        /// A document of `lines` lines; about one in `hostileEvery` is hostile (0: none).
        mutating func document(lines: Int, hostileEvery: Int) -> String {
            (0..<lines).map { _ in
                if hostileEvery > 0, next(hostileEvery) == 0 {
                    return StreamingMarkdownTests.hostileFragments[next(StreamingMarkdownTests.hostileFragments.count)]
                }
                return StreamingMarkdownTests.fragments[next(StreamingMarkdownTests.fragments.count)]
            }.joined(separator: next(9) == 0 ? "\r\n" : "\n")
        }
    }

    /// Streams `source` in chunks of 1 to `maxChunk` scalars and checks every step; returns
    /// how many blocks were closed at the end.
    static func stream(_ source: String, maxChunk: Int, generator: inout Generator, _ label: String) -> Int {
        let scalars = Array(source.unicodeScalars)
        var streaming = StreamingMarkdown()
        var end = 0
        while end < scalars.count {
            end = min(scalars.count, end + 1 + generator.next(maxChunk))
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[..<end])
            let prefix = String(view)
            let blocks = streaming.update(prefix).blocks
            if blocks != MD.render(prefix) {
                Issue.record("\(label): differs at \(end) of \(scalars.count) scalars")
                return -1
            }
        }
        return streaming.closedCount
    }

    /// Documents made of ordinary Markdown lines: the same blocks as the whole renderer
    /// at every step, and most of them closed by the end (the incremental path is in use).
    @Test(arguments: 0..<40)
    func generatedDocumentsStreamAsTheWholeRendererRenders(_ seed: Int) {
        var generator = Generator(seed: UInt64(seed) &* 2_654_435_761 &+ 17)
        let source = generator.document(lines: 60, hostileEvery: 0)
        let closed = Self.stream(source, maxChunk: 40, generator: &generator, "seed \(seed)")
        // Not every document closes blocks (one made a single open fence does not).
        #expect(closed >= 0)
        #expect(closed <= MD.render(source).count)
    }

    /// The same with hostile lines mixed in, one scalar at a time and in large chunks.
    @Test(arguments: 0..<24)
    func hostileStreamsRenderAsTheWholeRendererRenders(_ seed: Int) {
        var generator = Generator(seed: UInt64(seed) &* 40_503 &+ 99)
        let source = generator.document(lines: 40, hostileEvery: 6)
        #expect(Self.stream(source, maxChunk: seed % 2 == 0 ? 1 : 200, generator: &generator, "seed \(seed)") >= 0)
    }

    /// Across the generated documents the incremental path does close blocks: the test
    /// above is not passing because everything is parsed again each time.
    @Test func generatedDocumentsCloseMostOfTheirBlocks() {
        var closed = 0, total = 0
        for seed in 0..<12 {
            var generator = Generator(seed: UInt64(seed) &* 2_654_435_761 &+ 17)
            let source = generator.document(lines: 60, hostileEvery: 0)
            guard !source.contains("\r") else { continue }
            closed += max(0, Self.stream(source, maxChunk: 40, generator: &generator, "seed \(seed)"))
            total += MD.render(source).count
        }
        #expect(total > 50)
        #expect(closed * 2 > total, "\(closed) of \(total) blocks closed")
    }

    /// A reply past the size limit in bytes (text in a script of three bytes a character):
    /// once the sanitizer cut it, more text is not rendered again.
    @Test func aCutSourceIsNotRenderedAgainAsItGrows() {
        var streaming = StreamingMarkdown()
        let paragraph = String(repeating: "漢字の段落", count: 40) + "\n\n"
        var text = String(repeating: paragraph, count: 120)
        #expect(text.utf8.count > MD.Limits.sourceBytes && text.unicodeScalars.count < 65_536)
        let whole = streaming.update(text)
        #expect(whole.blocks == MD.render(text) && whole.reparsed == whole.blocks.count)
        for _ in 0..<5 {
            text += paragraph
            let more = streaming.update(text)
            #expect(more.reparsed == 0)
            #expect(more.blocks == MD.render(text))
        }
        // An escape introducer could reach back over what was drawn: rendered again.
        text += "\u{1B}[0m"
        let hostile = streaming.update(text)
        #expect(hostile.reparsed == hostile.blocks.count && hostile.blocks == MD.render(text))
        text += "more"
        #expect(streaming.update(text).reparsed > 0)
        // A rewritten reply of that size is rendered again, too.
        let other = "# Other\n\n" + text
        let rewritten = streaming.update(other)
        #expect(rewritten.reparsed == rewritten.blocks.count && rewritten.blocks == MD.render(other))
    }

    /// Past the limit in bytes but not once sanitized (hidden characters): nothing was cut,
    /// so more text does change what is drawn, and it is rendered.
    @Test func aLongSourceThatIsNotCutKeepsRendering() {
        var streaming = StreamingMarkdown()
        var text = "start\n\n" + String(repeating: "\u{200B}", count: 30_000) + "end"
        #expect(text.utf8.count > MD.Limits.sourceBytes)
        #expect(!StreamingMarkdown.isCut(text))
        #expect(streaming.update(text).blocks == MD.render(text))
        text += " and more\n\nlast"
        let more = streaming.update(text)
        #expect(more.reparsed == 3 && more.blocks == MD.render(text))
    }

    // MARK: The byte helpers

    @Test func extendsComparesBytes() {
        #expect(StreamingMarkdown.extends("abc", ""))
        #expect(StreamingMarkdown.extends("", ""))
        #expect(StreamingMarkdown.extends("abcdef", "abc"))
        #expect(!StreamingMarkdown.extends("abXdef", "abc"))
        #expect(!StreamingMarkdown.extends("ab", "abc"))
        // Bytes, not canonical equivalence: a composed é does not continue a decomposed one.
        #expect(!StreamingMarkdown.extends("\u{E9}x", "e\u{301}"))
    }

    @Test func plainTextHasOnlyLineFeedsAndNoIntroducers() {
        #expect(StreamingMarkdown.isPlain("plain\n\ttext é 漢 👍", from: 0))
        for hostile in ["a\rb", "a\u{0B}b", "a\u{0C}b", "a\u{1B}[0m", "a\u{7F}", "a\u{85}b", "a\u{9B}0m", "a\u{2028}b", "a\u{2029}b", "\u{0}"] {
            #expect(!StreamingMarkdown.isPlain(hostile, from: 0), "\(hostile.unicodeScalars.map(\.value))")
        }
        // Neighbours of the bytes it looks for.
        #expect(StreamingMarkdown.isPlain("a\u{A0}b\u{2027}c\u{202A}d\u{2100}e", from: 0))
        // Only what is new is read.
        #expect(StreamingMarkdown.isPlain("a\rb", from: 2))
    }

    @Test func aLineOffsetCountsLineFeeds() {
        #expect(StreamingMarkdown.offset(ofLine: 0, in: "") == 0)
        #expect(StreamingMarkdown.offset(ofLine: 2, in: "a\nbé\nc") == 6)
        #expect(StreamingMarkdown.offset(ofLine: 1, in: "a\n") == 2)
        #expect(StreamingMarkdown.offset(ofLine: 3, in: "a\nb\nc") == nil)
    }

    @Test func theTailIsSanitizedAsInsideTheWhole() {
        // Indentation after a line break is the block's own.
        #expect(StreamingMarkdown.sanitized("    code\n  - item", isStart: false).text == "    code\n  - item")
        // At the start the sanitizer trims, and the lines that went are counted.
        let start = StreamingMarkdown.sanitized(" \n\t\n  # T\u{200B}\tx  ", isStart: true)
        #expect(start.text == "# T    x")
        #expect(start.skippedLines == 2)
        #expect(StreamingMarkdown.sanitized("", isStart: true).text.isEmpty)
        // A tail that is all whitespace leaves nothing, and a mark at its start stays a mark.
        #expect(StreamingMarkdown.sanitized("  \n ", isStart: false).text.isEmpty)
        #expect(StreamingMarkdown.sanitized("\u{301}a", isStart: false).text == "\u{301}a")
    }
}
