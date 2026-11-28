/// Counts the lines a unified diff adds and removes. Inside a hunk the `@@ -a,b +c,d @@`
/// header says how many lines belong to it, so a removed line that reads `--- x` is still
/// counted; outside hunks, `---` / `+++` file headers are skipped and other `+` / `-`
/// lines are counted (diffs without hunk headers).
struct CodexDiffStats: Equatable {
    var added = 0
    var removed = 0

    private static let plus = UInt8(ascii: "+")
    private static let minus = UInt8(ascii: "-")
    private static let noNewline = UInt8(ascii: "\\")
    private static let at = UInt8(ascii: "@")
    /// A hunk header whose counts can't be read covers everything up to the next header.
    private static let unboundedHunk = Int.max / 2

    init(added: Int = 0, removed: Int = 0) {
        self.added = added
        self.removed = removed
    }

    init(diff: String) {
        var oldLeft = 0
        var newLeft = 0
        for line in diff.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            let first = line.first
            if oldLeft > 0 || newLeft > 0, first != Self.at {
                switch first {
                case Self.plus: added += 1; newLeft -= 1
                case Self.minus: removed += 1; oldLeft -= 1
                case Self.noNewline: break
                default: oldLeft -= 1; newLeft -= 1
                }
                continue
            }
            if first == Self.at, line.starts(with: "@@ ".utf8) {
                (oldLeft, newLeft) = Self.hunkCounts(Substring(line))
            } else if line.starts(with: "+++".utf8) || line.starts(with: "---".utf8) {
                continue
            } else if first == Self.plus {
                added += 1
            } else if first == Self.minus {
                removed += 1
            }
        }
    }

    /// The old and new line counts of `@@ -a[,b] +c[,d] @@`; unbounded when unreadable.
    private static func hunkCounts(_ header: Substring) -> (Int, Int) {
        let fields = header.split(separator: " ", maxSplits: 3)
        guard fields.count >= 3, fields[1].first == "-", fields[2].first == "+",
              let old = count(fields[1].dropFirst()), let new = count(fields[2].dropFirst())
        else { return (unboundedHunk, unboundedHunk) }
        return (old, new)
    }

    /// `start[,count]` → count (1 when omitted).
    private static func count(_ range: Substring) -> Int? {
        let parts = range.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count <= 2, Int(parts[0]) != nil else { return nil }
        guard parts.count == 2 else { return 1 }
        guard let value = Int(parts[1]), value >= 0 else { return nil }
        return value
    }
}
