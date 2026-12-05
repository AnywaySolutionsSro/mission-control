import Foundation

/// How the full table view orders its rows: by one column, ascending or descending.
///
/// Numeric-aware: two cells that both read as numbers (`1,234.5`, `-3`, `12%`, `$5`)
/// compare as numbers; a number comes before text; text compares as Finder does (`file2`
/// before `file10`). Empty cells come last either way. Equal cells keep the table's order.
public struct TableSort: Hashable, Sendable {
    public let column: Int
    public let ascending: Bool

    public init(column: Int, ascending: Bool) {
        self.column = column
        self.ascending = ascending
    }

    /// What a click on `column`'s header makes of `sort`: ascending, then descending, then
    /// off; another column starts ascending.
    public static func next(after sort: TableSort?, column: Int) -> TableSort? {
        guard let sort, sort.column == column else { return TableSort(column: column, ascending: true) }
        return sort.ascending ? TableSort(column: column, ascending: false) : nil
    }

    /// `rows` (indices into `table.rows`) in this order.
    public func ordered(_ rows: [Int], in table: MarkdownTable) -> [Int] {
        let keys = table.rows.map { Key($0[column].plain) }
        return rows.sorted { left, right in
            switch Self.compare(keys[left], keys[right], ascending: ascending) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: left < right
            }
        }
    }

    struct Key {
        let text: String
        let number: Double?

        init(_ text: String) {
            self.text = text
            number = TableSort.number(text)
        }
    }

    static func compare(_ left: Key, _ right: Key, ascending: Bool) -> ComparisonResult {
        // Empty cells last, whichever way.
        switch (left.text.isEmpty, right.text.isEmpty) {
        case (true, true): return .orderedSame
        case (true, false): return .orderedDescending
        case (false, true): return .orderedAscending
        case (false, false): break
        }
        let result = valueOrder(left, right)
        guard !ascending else { return result }
        switch result {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    static func valueOrder(_ left: Key, _ right: Key) -> ComparisonResult {
        switch (left.number, right.number) {
        case let (lhs?, rhs?): lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
        case (.some, nil): .orderedAscending
        case (nil, .some): .orderedDescending
        case (nil, nil): left.text.localizedStandardCompare(right.text)
        }
    }

    /// The number `text` reads as: digits with an optional sign, decimal point, thousands
    /// commas, a leading currency sign and a trailing `%`; nil for anything else. Finite only.
    static func number(_ text: String) -> Double? {
        var body = Substring(text.trimmingCharacters(in: .whitespaces))
        if body.last == "%" { body = body.dropLast() }
        var sign = ""
        if let first = body.first, first == "-" || first == "+" || first == "−" {
            sign = first == "+" ? "" : "-"
            body = body.dropFirst()
        }
        if let first = body.first, "$€£¥".contains(first) { body = body.dropFirst() }
        let digits = body.filter { $0 != "," }
        guard !digits.isEmpty, digits.count <= 40, digits.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let value = Double(sign + digits), value.isFinite else { return nil }
        return value
    }
}
