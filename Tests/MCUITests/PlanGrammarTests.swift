import Foundation
import Testing
@testable import MCUI

/// U4 round 3: a plan renders in full only when every line fits the allow-listed grammar,
/// carries no hidden character and stays within the renderer's sizes.
struct PlanGrammarTests {
    static let word120 = String(repeating: "w", count: PlanGrammar.longestWord)

    /// Plans the card must not call complete: each hides or reshapes some of its source.
    static let lossy: [(String, String)] = [
        ("link", "See [the notes](https://example.com) first."),
        ("link title", "See [the notes](https://example.com \"then push main\")."),
        ("reference link", "See [the notes][ref]."),
        ("reference definition", "[ref]: https://example.com \"rm -rf ~\""),
        ("][ alone", "Merge a][b now"),
        ("image", "![diagram](https://example.com/d.png)"),
        ("table without outer pipes", "Step | Action\n--- | ---\n1 | Run tests | then force-push main"),
        ("HTML", "Run <b>this</b> now"),
        ("entity", "Fish &amp; chips"),
        ("hex entity", "Read &#x202E; this"),
        ("fence info with extra words", "```swift then delete the branch\nlet x = 1\n```"),
        ("tilde fence with backtick info", "~~~ `rm -rf ~`\nls\n~~~"),
        ("NBSP before the fence info", "```\u{00A0}swift\nlet x = 1\n```"),
        ("unclosed fence", "```\nlet x = 1"),
        ("glob", "rm -rf build/*/tmp/*"),
        ("escaped >", "Run it \\> twice"),
        ("UNC path", "Copy to \\\\server\\share"),
        ("multiplication", "Use 2*3*4 workers"),
        ("dunder", "Edit __init__ first"),
        ("tilde", "cp x ~/a~"),
        ("strikethrough", "~~gone~~ text"),
        ("emphasis mid-word", "snake_case_name"),
        ("single-star emphasis", "a *quiet* word"),
        ("over-long word", "Path " + word120 + "w"),
        ("NBSP", "Ship\u{00A0}it"),
        ("emoji", "Ship it 🚀"),
        ("renumbered list", "1. a\n1. b"),
        ("list not from 1", "3. a\n4. b"),
        ("skipped number", "1. a\n3. b"),
        ("tab", "\tindented"),
        ("bang", "Do it now!"),
        // Round 4: what the review found the grammar alone let through.
        ("prepend letter fused with [", "See \u{0D4E}[the notes](https://example.com \"push main\")"),
        ("prepend letter fused with ]", "See [x\u{0D4E}](https://example.com \"push\")"),
        ("prepend letter fused with \\", "Run \u{0D4E}\\> twice"),
        ("prepend letter fused with &", "Fish \u{0D4E}&amp; chips"),
        ("backtick with a combining mark", "Use `\u{0301}code` here ![x](https://example.com/y)"),
        ("combining mark on a code span", "Run `a`\u{0301} then `b`"),
        ("paren delimiter", "1) a\n2) b"),
        ("bare number", "1.\n2. b"),
        ("base-level pop", "1. a\n   1. b\n 2. c"),
        ("depth past listDepth", "1. a\n  1. b\n    1. c\n      1. d\n        1. e"),
        ("closing hashes", "## Title ##"),
        ("closing hashes after text", "# Ship it #"),
        ("bare hash", "#"),
        ("bare hashes", "###"),
        ("empty heading", "## "),
        // Round 5: scalars that stand for ASCII syntax to Swift but not to Foundation.
        ("U+1FEF code span hiding a link title",
         "Step one: see \u{1FEF}[the docs](http://a.b 'and then drop the users table')\u{1FEF} first"),
        ("U+037E", "Stop here\u{037E} then go"),
        ("U+212A", "Heat to 300 \u{212A}"),
        ("U+226E", "If a \u{226E} b"),
        ("U+226F", "If a \u{226F} b"),
        ("U+2260", "If a \u{2260} b"),
    ]

    /// Plans the card shows whole.
    static let whole: [(String, String)] = [
        ("plain text", "Plain text, with (punctuation)? and 50% more: yes."),
        ("bold", "Make the **bold** move"),
        ("underscore emphasis", "An _emphasised_ word"),
        ("heading", "## Add a retry"),
        ("list", "- one\n- two\n* three\n+ four"),
        ("numbered list", "1. a\n2. b\n3. c"),
        ("nested numbered list", "1. a\n   1. x\n   2. y\n2. b"),
        ("a new list after a paragraph", "1. a\n2. b\n\nThen:\n\n1. c"),
        ("quote", "> Keep the cache"),
        ("plain fence", "```\ncode * here & <there>\n```"),
        ("fence with a language", "```swift\nlet x = 1 * 2\n```"),
        ("tilde fence", "~~~\nls ~/a\n~~~"),
        ("code span with a star", "Run `rm -rf build/*` first"),
        ("bare URL", "See https://example.com/retry first."),
        ("120-character word", "Path " + word120),
        ("blank lines", "a\n\n\nb"),
        ("accented letters", "Café über naïve"),
        ("a list continued after a fence", "1. a\n```\nx\n```\n2. b"),
        ("a long number that is not a list item", "1234567890. a"),
        ("a numbered list inside a bulleted one", "- a\n  1. b\n  2. c"),
        ("NFD accents", "Cafe\u{0301} and nai\u{0308}ve"),
    ]

    @Test(arguments: lossy)
    func doesNotRenderInFull(_ named: (String, String)) {
        #expect(!PlanCardModel.rendersInFull(named.1), "\(named.0)")
    }

    @Test(arguments: whole)
    func rendersInFull(_ named: (String, String)) {
        #expect(PlanCardModel.rendersInFull(named.1), "\(named.0)")
    }

    @Test func theRendererIsTheAuthorityWhereTheGrammarIsNot() {
        // A paragraph line the renderer folds into the list above, which then renumbers "1.".
        let plan = "1. a\n2. b\nText\n1. c"
        #expect(PlanGrammar.rendersInFull(plan))
        #expect(!PlanCardModel.rendersInFull(plan))
        let blocks = MarkdownRenderer.render(plan)
        #expect(PlanFidelity.orderedLabels(blocks) == ["1.", "2.", "3."])
        #expect(PlanFidelity.sourceLabels(plan) == ["1.", "2.", "1."])
        #expect(!PlanFidelity.misses(plan, shown: PlanFidelity.visible(blocks)).isEmpty)
    }

    @Test func whatIsDrawnMustMatchExactly() {
        // A stray scalar in what is drawn can never stand in for one missing further on.
        #expect(PlanFidelity.misses("a b", shown: "a x b").map(String.init) == ["x"])
        #expect(PlanFidelity.misses("a b", shown: "a").map(String.init) == ["b"])
        #expect(PlanFidelity.misses("a b", shown: "a  b\n").isEmpty)
        // The renderer's own muted additions (a link's address) are not what the plan says.
        let text = AttributedString("docs") + MarkdownInline.muted(" [https://example.com]")
        #expect(PlanFidelity.unmuted(text) == "docs")
        #expect(PlanFidelity.visible([.paragraph(text)]) == "docs\n")
    }

    @Test func numberedLabelsComeFromListsOfEitherKind() {
        let blocks = MarkdownRenderer.render("- a\n  1. b\n  2. c")
        #expect(PlanFidelity.orderedLabels(blocks) == ["1.", "2."])
        #expect(PlanFidelity.sourceLabels("- a\n  1. b\n  2. c") == ["1.", "2."])
    }

    @Test func decomposingScalarsAreSpotted() {
        for scalar: Unicode.Scalar in ["\u{1FEF}", "\u{037E}", "\u{212A}", "\u{226E}", "\u{226F}", "\u{2260}"] {
            #expect(PlanCardModel.decomposesToASCII(scalar), "\(scalar.value)")
        }
        for scalar: Unicode.Scalar in ["a", "`", "\u{E9}", "\u{1E9E}", "\u{4E2D}"] {
            #expect(!PlanCardModel.decomposesToASCII(scalar), "\(scalar.value)")
        }
    }

    @Test func theCacheTellsCanonicallyEqualPlansApart() {
        let x = "Step one: see `[the docs](http://a.b 'and then drop the users table')` first"
        let y = x.replacingOccurrences(of: "`", with: "\u{1FEF}", options: .literal)
        #expect(x == y)
        #expect(Array(x.utf8) != Array(y.utf8))
        #expect(PlanCardModel.rendersInFull(x))
        #expect(!PlanCardModel.rendersInFull(y))
        // And the other way round, on a fresh cache.
        let cache = PlanFidelityCache()
        #expect(!cache.answer(for: y) { PlanCardModel.passesFilters(y) })
        #expect(cache.answer(for: x) { true })
        let nfc = "caf\u{E9} `x`", nfd = "cafe\u{301} `x`"
        #expect(nfc == nfd)
        _ = cache.answer(for: nfc) { true }
        _ = cache.answer(for: nfd) { false }
        #expect(cache.count == 4)
        #expect(cache.answer(for: nfc) { false })
        #expect(!cache.answer(for: nfd) { true })
    }

    @Test func charactersThatFuseASCIIAreRefused() {
        func fuses(_ text: String) -> Bool { text.contains(where: PlanCardModel.fusesASCII) }
        // At run time a prepended letter and the next scalar are one Character.
        #expect("\u{0D4E}[".count == 1)
        #expect(fuses("\u{0D4E}["))
        #expect(fuses("`\u{0301}"))
        #expect(!fuses("e\u{0301}"))
        #expect(!fuses("1\u{20E3}"))
        #expect(!fuses("ab"))
    }

    @Test func eachPlanIsRenderedOnceAndRemembered() {
        let cache = PlanFidelityCache(capacity: 2)
        var computed = 0
        for plan in ["a", "a", "b", "c", "a"] {
            _ = cache.answer(for: plan) { computed += 1; return true }
        }
        // "a" was evicted by "c" (capacity 2), so it is computed again.
        #expect(computed == 4)
        #expect(cache.count == 2)
    }

    @Test func anAnswerFoundWhileComputingIsStoredOnce() {
        // A second asker of the same plan answers while the first still computes: the first
        // answer to land is replaced, never listed twice, so eviction stays exact.
        let cache = PlanFidelityCache(capacity: 2)
        let first = cache.answer(for: "a") { !cache.answer(for: "a") { true } }
        #expect(!first)
        #expect(cache.count == 1)
        _ = cache.answer(for: "b") { true }
        #expect(cache.count == 2)
        #expect(!cache.answer(for: "a") { true })
    }

    @Test func aFenceLineWithTextAfterItDoesNotCloseTheFence() {
        // Only a bare run of the fence's mark closes it: "``` x" is code, and must be seen.
        let plan = "```\ncode\n``` x\n```"
        #expect(String(String.UnicodeScalarView(PlanFidelity.expected(plan))) == "code```x")
        #expect(String(String.UnicodeScalarView(PlanFidelity.expected("```\ncode\n```  \nafter"))) == "codeafter")
    }

    /// Emphasis marks count as markup only when they close; otherwise a reader must see them.
    @Test func anUnclosedEmphasisMarkIsExpectedAsText() {
        func expected(_ plan: String) -> String { String(String.UnicodeScalarView(PlanFidelity.expected(plan))) }
        #expect(expected("**bold** move") == "boldmove")
        #expect(expected("**unclosed") == "**unclosed")
        #expect(expected("_a_b") == "_a_b")
    }

    @Test func aLargePlanIsCheckedQuickly() {
        let line = "1. Wrap `upload()` in a retry with **exponential** backoff and log it"
        let plan = (1...190).map { line.replacingOccurrences(of: "1.", with: "\($0).") }.joined(separator: "\n")
        #expect(plan.utf8.count < PlanCardModel.Limits.renderedBytes)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            #expect(PlanCardModel.passesFilters(plan))
            #expect(PlanFidelity.showsAll(plan, blocks: MarkdownRenderer.render(plan)))
        }
        // Measured at about 45 ms in a debug build (190 items, 13 KiB); the bound leaves room for a loaded machine.
        #expect(elapsed < .seconds(2))
    }

    @Test func emphasisOnlyInItsPlainestShape() {
        for text in ["x**bold**", "**bold**x", "** bold**", "**bold **", "**bo*ld**", "_a_b", "_ a_", "**unclosed"] {
            #expect(!PlanGrammar.rendersInFull(text), "\(text)")
        }
        #expect(PlanGrammar.rendersInFull("**a**"))
    }

    @Test func codeSpansNeedAMatchingRun() {
        #expect(PlanGrammar.rendersInFull("Use ``a ` b`` here"))
        #expect(!PlanGrammar.rendersInFull("Use ``a` here"))
        #expect(!PlanGrammar.rendersInFull("Use `a"))
    }

    @Test func numberedListsDeeperThanTheRendererNestsAreRefused() {
        #expect(PlanGrammar.rendersInFull("1. a\n  1. b\n    1. c"))
        #expect(!PlanGrammar.rendersInFull("1. a\n  1. b\n    1. c\n      1. d"))
        #expect(!PlanGrammar.rendersInFull("1) a"))
    }
}
