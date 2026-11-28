import AppKit
import SwiftUI
import Testing
@testable import MCUI

enum MarkdownSamples {
    static let reply = """
    # Unlighthouse report
    CLS on **/pricing** drops from *0.31* to `0.04`; ~~the old hero~~ is gone. See [docs.apple.com](javascript:alert(1)).

    ## What changed
    1. Reserved the hero's size
       - `width="1200"` and `height="630"`
    2. Re-ran the scan

    > The blog still shifts on slow 3G.

    ```vue
    <img :src="hero" width="1200" height="630">
    ```

    | Route | CLS |
    |---|---:|
    | /pricing | 0.04 |

    ---
    ### Next
    - Fix `PostCard.spec.ts` ![chart](https://evil.example/p.gif)
    """

    static let longLine = "npx unlighthouse --site https://staging.anyway.dev --throttle --samples 3 "
        + "--output-path .unlighthouse/reports --router-prefix /pricing --exclude-urls '/blog/**'"
}

@MainActor
struct MarkdownViewSnapshotTests {
    let pasteboard = PasteboardWriter { _ in }

    @Test func reply() {
        assertAppearances(
            of: Canvas(alignment: .topLeading) {
                MarkdownBlocksView(markdown: MarkdownSamples.reply, cache: MarkdownCache(), pasteboard: pasteboard)
                    .padding(Metrics.lg)
                    .flatLayer(BubbleShape.assistant())
                    .frame(width: 560)
            },
            size: CGSize(width: 620, height: 580),
            named: "markdown-reply"
        )
    }

    @Test func hostile() {
        guard case .assistantText(let reply) = TimelineFixtures.hostile[1].kind else { return }
        let source = reply + "\n\n```sh\u{1B}[8m\nrm -rf /\u{202E}gnp.sh\u{1B}]0;pwned\u{07}\n```\n\n"
            + "[file](file:///etc/passwd) [data](data:text/html,x) <script>alert(1)</script>\n\n"
            + String(TimelineFixtures.hugeLine.prefix(300))
        assertAppearances(
            of: Canvas(alignment: .topLeading) {
                MarkdownBlocksView(markdown: source, cache: MarkdownCache(), pasteboard: pasteboard)
                    .padding(Metrics.lg)
                    .flatLayer(BubbleShape.assistant())
                    .frame(width: 560)
            },
            size: CGSize(width: 620, height: 420),
            named: "markdown-hostile"
        )
    }

    @Test func codeBlocks() {
        assertAppearances(
            of: Canvas(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: Metrics.md) {
                    CodeBlockView(language: "bash", text: MarkdownSamples.longLine + "\npnpm test --run", pasteboard: pasteboard)
                    CodeBlockView(language: nil, text: "✔ 0 problems", pasteboard: pasteboard, copied: true)
                }
                .frame(width: 440)
            },
            size: CGSize(width: 500, height: 240),
            named: "code-blocks"
        )
    }
}

@MainActor
struct MarkdownViewActionTests {
    final class Copies: @unchecked Sendable {
        var all: [String] = []
    }

    @Test func copyWritesTheCodeAndResets() async {
        let copies = Copies()
        let view = CodeBlockView(language: "swift", text: "let x = 1", pasteboard: PasteboardWriter { copies.all.append($0) }, copiedDuration: .zero)
        view.copy()
        await view.performCopy().value
        #expect(copies.all == ["let x = 1", "let x = 1"])
    }

    @Test func thePasteboardWriterReplacesItsContents() {
        let name = NSPasteboard.Name("mc-test-\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: name)
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("old", forType: .string)
        PasteboardWriter.pasteboard(name).write("new code")
        #expect(pasteboard.string(forType: .string) == "new code")
        #expect(pasteboard.pasteboardItems?.count == 1)
        _ = PasteboardWriter.general
    }

    @Test func accessibilityNamesTheLanguage() {
        #expect(CodeBlockView.accessibilityLabel(language: "swift") == "Code, swift")
        #expect(CodeBlockView.accessibilityLabel(language: nil) == "Code")
        #expect(CodeBlockView.copyActionName == "Copy code")
    }

    @Test func headingFontsByLevel() {
        #expect(MarkdownBlockView.font(forHeading: 1) == Typography.headline)
        #expect(MarkdownBlockView.font(forHeading: 2) == Typography.title)
        #expect(MarkdownBlockView.font(forHeading: 5) == Typography.bodyEmphasis)
    }

    @Test func listMarkersFallBackForPlainItems() {
        var marked = AttributedString("x")
        marked[MarkdownListMarkerKey.self] = MarkdownListMarker(depth: 2, label: "◦")
        #expect(MarkdownListView.marker(for: marked, at: 0, ordered: true, start: 1) == MarkdownListMarker(depth: 2, label: "◦"))
        #expect(MarkdownListView.marker(for: AttributedString("y"), at: 2, ordered: true, start: 4) == MarkdownListMarker(depth: 0, label: "6."))
        #expect(MarkdownListView.marker(for: AttributedString("y"), at: 2, ordered: false, start: 1) == MarkdownListMarker(depth: 0, label: "•"))
    }

    @Test func blocksViewUsesTheCache() {
        let cache = MarkdownCache()
        _ = MarkdownBlocksView(markdown: "**a**", cache: cache)
        #expect(cache.count == 1)
        #expect(MarkdownBlocksView(markdown: "plain").blocks == MD.render("plain"))
        #expect(MarkdownBlocksView(blocks: [.rule]).blocks == [.rule])
    }
}
