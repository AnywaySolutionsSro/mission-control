import MCProtocol
import SwiftUI

/// A file of the session, read-only: monospaced lines with numbers, no syntax colours,
/// search within the file (⌘F; Return and ⇧Return step through matches), and for
/// Markdown files a rendered view (the safe renderer).
struct FileViewerPane: View {
    @Bindable var review: ReviewModel
    @Bindable var viewer: FileViewerModel

    var body: some View {
        VStack(spacing: 0) {
            header
            if viewer.isSearching {
                FileSearchBar(viewer: viewer)
            }
            Rectangle().fill(Palette.stroke).frame(height: 1)
            content
        }
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Button(action: review.closeFile) {
                PillLabel(title: "Diff", symbol: "chevron.left", key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            Text(verbatim: viewer.displayPath)
                .font(Typography.mono.weight(.medium))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text(verbatim: viewer.refusal == nil ? viewer.summary : "")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            if viewer.isMarkdown {
                Toggle("Rendered", isOn: $viewer.showsRendered)
                    .toggleStyle(.button)
                    .help("Show the Markdown rendered")
            }
            Button(action: viewer.beginSearch) {
                PillLabel(title: "Find", symbol: "magnifyingglass", key: "⌘F")
            }
            .buttonStyle(PillStyle(kind: .outline))
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.sm)
    }

    @ViewBuilder private var content: some View {
        if let refusal = viewer.refusal {
            ReviewNote(text: refusal)
        } else if viewer.lines.isEmpty {
            ReviewNote(text: viewer.isLoading ? "Loading file…" : "The file is empty.")
        } else if viewer.isMarkdown, viewer.showsRendered {
            ScrollView(.vertical) {
                ReviewMarkdownView(blocks: viewer.renderedBlocks)
                    .padding(Metrics.xl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(viewer.lines.indices, id: \.self) { index in
                        FileLineView(number: index + 1, text: viewer.lines[index], match: Self.match(viewer, index))
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, Metrics.sm)
            }
            .scrollPosition(id: $viewer.scrollTarget, anchor: .center)
        }
    }

    static func match(_ viewer: FileViewerModel, _ index: Int) -> FileLineView.Match {
        if viewer.currentMatchLine == index { return .current }
        return viewer.matches.contains(index) ? .other : .none
    }
}

struct FileLineView: View {
    enum Match { case none, other, current }

    let number: Int
    let text: String
    let match: Match

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Text(verbatim: String(number))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: ReviewDiffLineView.gutter + 8, alignment: .trailing)
            Text(verbatim: DiffLineView.display(text))
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Typography.monoSmall)
        .padding(.trailing, Metrics.md)
        .padding(.vertical, 1)
        .background(Self.fill(match))
        .id(number - 1)
    }

    static func fill(_ match: Match) -> Color {
        switch match {
        case .none: .clear
        case .other: Palette.warningSoft
        case .current: Palette.warningGlow
        }
    }
}

/// The find bar: query, match count, previous/next and Done.
struct FileSearchBar: View {
    @Bindable var viewer: FileViewerModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Palette.textTertiary)
            TextField("Find in file", text: $viewer.query)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .focused($focused)
                .onSubmit(next)
                .onAppear(perform: focus)
            Text(verbatim: viewer.matchText)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize()
            Button(action: previous) {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .shift)
            Button(action: next) {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.plain)
            Button(action: viewer.endSearch) {
                PillLabel(title: "Done", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
        }
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.xs)
    }

    func next() {
        viewer.moveMatch(by: 1)
    }

    func previous() {
        viewer.moveMatch(by: -1)
    }

    func focus() {
        focused = true
    }
}

/// Markdown blocks drawn as plain SwiftUI text: nothing is fetched, nothing is clickable.
struct ReviewMarkdownView: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ForEach(blocks.indices, id: \.self) { index in
                ReviewMarkdownBlockView(block: blocks[index])
            }
        }
        .textSelection(.enabled)
    }
}

struct ReviewMarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(text).font(Typography.body).foregroundStyle(Palette.textPrimary)
        case .heading(let level, let text):
            Text(text).font(Self.headingFont(level)).foregroundStyle(Palette.textPrimary)
        case .bulletList(let items):
            list(items.map { ("•", $0) })
        case .numberedList(let start, let items):
            list(items.enumerated().map { ("\(start + $0.offset).", $0.element) })
        case .code(_, let text):
            Text(verbatim: text)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textPrimary)
                .padding(Metrics.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        case .quote(let text):
            Text(text)
                .font(Typography.body)
                .foregroundStyle(Palette.textSecondary)
                .padding(.leading, Metrics.md)
                .overlay(alignment: .leading) { Rectangle().fill(Palette.strokeStrong).frame(width: 3) }
        case .rule:
            Rectangle().fill(Palette.stroke).frame(height: 1)
        case .table(let table):
            MarkdownTableView(table: table)
        }
    }

    private func list(_ items: [(String, AttributedString)]) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            ForEach(items.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Text(verbatim: items[index].0).foregroundStyle(Palette.textTertiary)
                    Text(items[index].1).foregroundStyle(Palette.textPrimary)
                }
                .font(Typography.body)
            }
        }
    }

    static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: Typography.headline
        case 2: Typography.title
        default: Typography.bodyEmphasis
        }
    }
}
