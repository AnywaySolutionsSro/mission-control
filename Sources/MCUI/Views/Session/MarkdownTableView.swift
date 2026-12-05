import SwiftUI

/// Opens a table in the full table view (`TableViewerHost`); nil where nothing hosts it.
public struct TableOpener {
    public let open: @MainActor (MarkdownTable) -> Void

    public init(open: @escaping @MainActor (MarkdownTable) -> Void) {
        self.open = open
    }
}

extension EnvironmentValues {
    @Entry var tableOpener: TableOpener?
}

/// A Markdown table in the conversation: a grid with a header row, the Markdown's column
/// alignment and cells that wrap, on a flat well like a code block's, with Copy (as
/// Markdown) and Open (the full table view, also on a double-click). Its first
/// `MarkdownTable.inlineRows` rows show, then "Show all N rows". A table too wide for the
/// conversation scrolls sideways in its own frame. Text is selectable.
///
/// Nothing in it reads geometry: the grid (`TableGridLayout`) works its columns out from
/// widths measured when the table was parsed, once per width.
public struct MarkdownTableView: View {
    static let copyActionName = "Copy table as Markdown"
    static let openActionName = "Open table"
    static let label = "table"

    let table: MarkdownTable
    let pasteboard: PasteboardWriter
    let copiedDuration: Duration
    @State private var copied: Bool
    @Environment(\.tableOpener) private var opener

    public init(
        table: MarkdownTable, pasteboard: PasteboardWriter = .general, copied: Bool = false,
        copiedDuration: Duration = CodeBlockView.copiedDuration
    ) {
        self.table = table
        self.pasteboard = pasteboard
        self.copiedDuration = copiedDuration
        _copied = State(initialValue: copied)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(Palette.stroke).frame(height: 1)
            grid
            if table.rows.count > table.inlineRowCount || table.droppedRows > 0 {
                Rectangle().fill(Palette.stroke).frame(height: 1)
                showAll
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous), fill: Palette.well)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        .simultaneousGesture(TapGesture(count: 2).onEnded(open))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.accessibilityLabel(table))
        .accessibilityAction(named: Text(Self.copyActionName), copy)
        .accessibilityAction(named: Text(Self.openActionName), open)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: Self.label)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
            Text(verbatim: Self.summary(table))
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            Button(action: copy) {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(Typography.small)
                    .foregroundStyle(copied ? Palette.success : Palette.textSecondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Self.copyActionName)
            .accessibilityLabel(Self.copyActionName)
            if opener != nil {
                Button(action: open) {
                    Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Self.openActionName)
                .accessibilityLabel(Self.openActionName)
            }
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
    }

    private var grid: some View {
        let layout = TableColumnLayout(measures: table.inlineMeasures, bounds: TableColumnLayout.inline)
        return ViewThatFits(in: .horizontal) {
            cells(TableGridLayout(columns: table.columnCount, widths: layout, scrolls: false))
            ScrollView(.horizontal) {
                cells(TableGridLayout(columns: table.columnCount, widths: layout, scrolls: true))
            }
            .scrollIndicators(.automatic)
        }
    }

    private func cells(_ layout: TableGridLayout) -> some View {
        layout {
            ForEach(0...table.inlineRowCount, id: \.self) { row in
                ForEach(0..<table.columnCount, id: \.self) { column in
                    TableCellView(table: table, row: row - 1, column: column, selectable: true)
                }
            }
        }
    }

    private var showAll: some View {
        Button(action: open) {
            Text(verbatim: Self.showAllTitle(table))
                .font(Typography.small)
                .foregroundStyle(opener == nil ? Palette.textTertiary : Palette.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(opener == nil)
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
    }

    static func summary(_ table: MarkdownTable) -> String {
        let rows = table.totalRows == 1 ? "1 row" : "\(table.totalRows) rows"
        let columns = table.columnCount + table.droppedColumns
        return rows + " × " + (columns == 1 ? "1 column" : "\(columns) columns")
    }

    static func showAllTitle(_ table: MarkdownTable) -> String {
        "Show all \(table.totalRows) rows"
    }

    static func accessibilityLabel(_ table: MarkdownTable) -> String {
        "Table, " + summary(table)
    }

    func open() {
        Self.open(table, with: opener)
    }

    static func open(_ table: MarkdownTable, with opener: TableOpener?) {
        opener?.open(table)
    }

    func copy() {
        performCopy()
    }

    /// Copies the table as Markdown and shows "Copied" for `copiedDuration`.
    @discardableResult
    func performCopy() -> Task<Void, Never> {
        pasteboard.write(TableExport.markdown(table))
        copied = true
        let duration = copiedDuration
        return Task { @MainActor in
            try? await Task.sleep(for: duration)
            copied = false
        }
    }
}

/// One cell (`row` -1 is the header): wrapping text, aligned as the Markdown says, with the
/// header's tint and a hairline under each row. VoiceOver reads a body cell with its
/// column's header ("Score: 31") and a header cell as a header.
struct TableCellView: View {
    static let font = Font.system(size: 12.5)
    static let headerFont = Font.system(size: 12.5, weight: .semibold)

    let table: MarkdownTable
    let row: Int
    let column: Int
    var selectable = false
    /// Off where the header's own button draws the tint across its sort arrow's room too.
    var tintsHeader = true

    var isHeader: Bool { row < 0 }
    var cell: MarkdownTable.Cell { isHeader ? table.header[column] : table.rows[row][column] }

    var body: some View {
        let alignment = table.alignments[column]
        Text(cell.text)
            .font(isHeader ? Self.headerFont : Self.font)
            .foregroundStyle(Palette.textPrimary)
            .multilineTextAlignment(Self.textAlignment(alignment))
            .lineSpacing(Metrics.xxs)
            .modifier(SelectableText(isEnabled: selectable))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Metrics.sm)
            .padding(.vertical, Metrics.xs + Metrics.xxs)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: Self.frameAlignment(alignment))
            .background { Rectangle().fill(isHeader && tintsHeader ? Palette.neutralSoft : Color.clear) }
            .overlay(alignment: .bottom) { Rectangle().fill(Palette.stroke).frame(height: 1) }
            .accessibilityLabel(Self.accessibilityLabel(table, row: row, column: column))
            .accessibilityAddTraits(isHeader ? .isHeader : [])
    }

    static func accessibilityLabel(_ table: MarkdownTable, row: Int, column: Int) -> String {
        guard row >= 0 else { return table.header[column].plain }
        return table.header[column].plain + ": " + table.rows[row][column].plain
    }

    static func textAlignment(_ alignment: MarkdownTable.Alignment) -> TextAlignment {
        switch alignment {
        case .none, .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    static func frameAlignment(_ alignment: MarkdownTable.Alignment) -> Alignment {
        switch alignment {
        case .none, .leading: .topLeading
        case .center: .top
        case .trailing: .topTrailing
        }
    }
}

/// Selectable text where `isEnabled`; the full table view selects cells instead.
struct SelectableText: ViewModifier {
    let isEnabled: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isEnabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}
