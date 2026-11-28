import Foundation
import MCProtocol

/// One file in the review's list, ready to draw: paths revealed, counts formatted.
public struct ReviewFileRow: Hashable, Identifiable, Sendable {
    /// The path exactly as the host named it (sent back to ask for the diff).
    public let id: String
    public let path: String
    /// "old → " for a rename or copy, else nil.
    public let oldPath: String?
    public let status: ChangeStatus
    public let added: Int?
    public let removed: Int?
    /// "binary", "too large" or nil.
    public let note: String?

    static let maxPath = 400

    init(_ file: ChangedFile) {
        id = file.path
        path = CardText.reveal(file.path, maxLength: Self.maxPath).text
        oldPath = file.oldPath.map { CardText.reveal($0, maxLength: Self.maxPath).text }
        status = file.status
        added = file.added
        removed = file.removed
        note = file.binary ? "binary" : (file.tooLarge ? "too large" : nil)
    }

    /// The last path component, for the list's emphasis.
    public var name: String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// The directory part with its trailing "/", or "".
    public var directory: String {
        String(path.dropLast(name.count))
    }

    /// The filter matches anywhere in the path, ignoring case.
    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || path.localizedCaseInsensitiveContains(trimmed)
            || (oldPath?.localizedCaseInsensitiveContains(trimmed) ?? false)
    }
}

/// One row of the unified diff pane.
public enum ReviewDiffRow: Hashable, Identifiable, Sendable {
    /// `@@ -a,b +c,d @@ section` of hunk `index`.
    case hunk(index: Int, header: String, collapsed: Bool)
    /// A line with its old and new numbers (nil where it has none).
    case line(id: Int, kind: DiffHunkLine.Kind, old: Int?, new: Int?, text: String)
    /// Unchanged lines git left out before hunk `before`.
    case gap(before: Int, count: Int)

    public var id: String {
        switch self {
        case .hunk(let index, _, _): "hunk-\(index)"
        case .line(let id, _, _, _, _): "line-\(id)"
        case .gap(let before, _): "gap-\(before)"
        }
    }

    /// The scroll target of hunk `index`.
    static func hunkId(_ index: Int) -> String {
        "hunk-\(index)"
    }

    /// The diff's rows: a gap before each hunk that starts past the previous one's end,
    /// the hunk's header, and its lines numbered from the header (unless collapsed).
    static func rows(_ hunks: [DiffHunk], collapsed: Set<Int>) -> [ReviewDiffRow] {
        var rows: [ReviewDiffRow] = []
        var nextNew = 1
        var lineId = 0
        for (index, hunk) in hunks.enumerated() {
            let start = max(hunk.newStart, 1)
            if start > nextNew {
                rows.append(.gap(before: index, count: start - nextNew))
            }
            nextNew = start + hunk.newCount
            rows.append(.hunk(index: index, header: hunk.header, collapsed: collapsed.contains(index)))
            var old = hunk.oldStart
            var new = hunk.newStart
            for line in hunk.lines {
                let numbers: (Int?, Int?)
                switch line.kind {
                case .context: numbers = (old, new); old += 1; new += 1
                case .added: numbers = (nil, new); new += 1
                case .removed: numbers = (old, nil); old += 1
                case .noNewline: numbers = (nil, nil)
                }
                if !collapsed.contains(index) {
                    rows.append(.line(id: lineId, kind: line.kind, old: numbers.0, new: numbers.1, text: line.text))
                }
                lineId += 1
            }
        }
        return rows
    }
}

/// Why a diff has no hunks to show, in words.
enum ReviewDiffNote {
    static func text(_ diff: FileDiff, status: ChangeStatus?) -> String? {
        if let refusal = diff.refusal { return CardText.plain(refusal, maxLength: 120).capitalizedFirst + "." }
        if diff.binary { return "Binary file — not shown as text." }
        if diff.tooLarge { return "Too large to show as a diff — open the file instead." }
        guard diff.hunks.isEmpty else { return nil }
        return status == .deleted ? "The file was deleted and was empty." : "No changes to show."
    }
}

extension String {
    /// The string with its first letter uppercased.
    var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}
