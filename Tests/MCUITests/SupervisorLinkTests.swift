import Foundation
import SwiftUI
import Testing
@testable import MCUI

/// ZF2 (Z3 I3): links in what the Supervisor writes are inert. The session view's renderer
/// keeps web links clickable for the agent's replies; the Supervisor's text loses every link,
/// and shows the URL as text beside the link's words.
@MainActor
@Suite struct SupervisorLinkTests {
    static let reply = """
    # See [details](https://attacker.example/?d=secret)
    Also https://bare.example/x and *[docs](https://docs.example)*.
    - [one](https://one.example)
    1. [two](https://two.example)
    > [quoted](https://three.example)

    ```
    https://code.example
    ```

    ---
    """

    static func links(_ blocks: [MarkdownBlock]) -> [URL] {
        blocks.flatMap { block -> [AttributedString] in
            switch block {
            case .paragraph(let text), .heading(_, let text), .quote(let text): [text]
            case .bulletList(let items), .numberedList(_, let items): items
            case .table(let table): ([table.header] + table.rows).flatMap { $0.map(\.text) }
            case .code, .rule: []
            }
        }.flatMap { text in text.runs.compactMap(\.link) }
    }

    static func text(_ blocks: [MarkdownBlock]) -> String {
        blocks.map { block -> String in
            switch block {
            case .paragraph(let text), .heading(_, let text), .quote(let text): String(text.characters)
            case .bulletList(let items), .numberedList(_, let items): items.map { String($0.characters) }.joined(separator: "\n")
            case .code(_, let text): text
            case .rule: "---"
            case .table(let table): ([table.header] + table.rows).map { $0.map(\.plain).joined(separator: " | ") }.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    @Test func theSupervisorsTextCarriesNoLinkAndShowsEachURL() {
        let cache = MarkdownCache()
        let rendered = cache.blocks(for: Self.reply)
        // The agent's renderer keeps web links clickable.
        #expect(!Self.links(rendered).isEmpty)
        let inert = ProjectMarkdown.blocks(Self.reply, cache: cache)
        #expect(Self.links(inert).isEmpty)
        #expect(inert.count == rendered.count)
        let shown = Self.text(inert)
        for url in ["https://attacker.example/?d=secret", "https://bare.example/x", "https://docs.example", "https://code.example"] {
            #expect(shown.contains(url), "\(url)")
        }
        // No underline is left to look like a link either.
        for block in inert {
            if case .paragraph(let text) = block { #expect(text.runs.allSatisfy { $0.underlineStyle == nil }) }
        }
        #expect(MarkdownBlock.rule.withoutLinks == .rule && MarkdownBlock.code(language: nil, text: "x").withoutLinks == .code(language: nil, text: "x"))
    }

    @Test func theProjectViewsDrawTheInertBlocks() {
        let view = ProjectMarkdown(text: Self.reply, font: .body, color: .primary, rendersMarkdown: true)
        let host = NSHostingView(rootView: view.frame(width: 400))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }
}
