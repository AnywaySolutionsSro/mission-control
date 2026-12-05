import Foundation

/// A table, or part of it, as text to paste: Markdown, CSV or TSV.
///
/// - **Markdown**: a GFM table of the cells' sources (formatting kept, pipes escaped), with
///   the header and the columns' alignment. Always has a header row.
/// - **CSV** (RFC 4180, lines ending in a line feed): a field holding a comma, a quote or a
///   line break is quoted, its quotes doubled.
/// - **TSV**: fields joined by tabs; a tab or line break inside a field becomes a space.
///   Pastes into Numbers and Excel as cells.
///
/// CSV and TSV use the cells' plain text. A field that a spreadsheet would read as a formula
/// (it starts with `=`, `+`, `-`, `@`, a tab or a carriage return, and is not a number) gets
/// a leading `'`: a table an agent wrote never runs as a formula where it is pasted.
public enum TableExport {
    public enum Format: String, CaseIterable, Sendable {
        case markdown, csv, tsv

        public var title: String {
            switch self {
            case .markdown: "Markdown"
            case .csv: "CSV"
            case .tsv: "TSV"
            }
        }
    }

    /// The rows `rows` (indices into `table.rows`) of the columns `columns`, in `format`.
    /// `header` adds the header row to CSV and TSV (Markdown always has it).
    public static func text(
        _ table: MarkdownTable, rows: [Int], columns: [Int], format: Format, header: Bool
    ) -> String {
        switch format {
        case .markdown:
            return markdown(table, rows: rows, columns: columns)
        case .csv, .tsv:
            let head = header ? [columns.map { table.header[$0].plain }] : []
            let body = rows.map { row in columns.map { table.rows[row][$0].plain } }
            return (head + body).map { line(of: $0, format: format) }.joined(separator: "\n")
        }
    }

    /// The whole table as Markdown.
    public static func markdown(_ table: MarkdownTable) -> String {
        markdown(table, rows: Array(table.rows.indices), columns: Array(table.header.indices))
    }

    static func markdown(_ table: MarkdownTable, rows: [Int], columns: [Int]) -> String {
        let head = "| " + columns.map { table.header[$0].source }.joined(separator: " | ") + " |"
        let rule = "| " + columns.map { delimiter(table.alignments[$0]) }.joined(separator: " | ") + " |"
        let body = rows.map { row in "| " + columns.map { table.rows[row][$0].source }.joined(separator: " | ") + " |" }
        return ([head, rule] + body).joined(separator: "\n")
    }

    static func delimiter(_ alignment: MarkdownTable.Alignment) -> String {
        switch alignment {
        case .none: "---"
        case .leading: ":---"
        case .center: ":---:"
        case .trailing: "---:"
        }
    }

    static func line(of fields: [String], format: Format) -> String {
        fields.map { format == .csv ? csvField(guarded($0)) : tsvField(guarded($0)) }
            .joined(separator: format == .csv ? "," : "\t")
    }

    static func csvField(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func tsvField(_ field: String) -> String {
        let flat = String(field.map { $0 == "\t" || $0.isNewline ? " " : $0 })
        guard flat.contains("\"") else { return flat }
        return "\"" + flat.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// `field` with a leading `'` when a spreadsheet would read it as a formula.
    static func guarded(_ field: String) -> String {
        guard let first = field.unicodeScalars.first, formulaStarts.contains(first), TableSort.number(field) == nil else {
            return field
        }
        return "'" + field
    }

    static let formulaStarts: Set<Unicode.Scalar> = ["=", "+", "-", "@", "\t", "\r"]
}
