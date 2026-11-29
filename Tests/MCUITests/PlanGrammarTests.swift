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
    ]

    @Test(arguments: lossy)
    func doesNotRenderInFull(_ named: (String, String)) {
        #expect(!PlanCardModel.rendersInFull(named.1), "\(named.0)")
    }

    @Test(arguments: whole)
    func rendersInFull(_ named: (String, String)) {
        #expect(PlanCardModel.rendersInFull(named.1), "\(named.0)")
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
        #expect(!PlanGrammar.rendersInFull("1234567890. a"))
    }
}
