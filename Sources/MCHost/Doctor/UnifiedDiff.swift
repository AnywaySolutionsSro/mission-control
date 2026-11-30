import Foundation

/// The host's line diff of a config change (spec §15.4): the card shows it, and the click
/// replays it on the file it was made from (`apply`), so what is written is what was shown.
///
/// Lines are split at "\n" bytes only and compared byte for byte, so a CR, a U+2028 or two
/// spellings of one accented letter are never taken for each other. A last line without a
/// line break is followed by `\ No newline at end of file`, as `diff -u` writes it.
enum UnifiedDiff {
    /// One line of a file, without its "\n"; `ended` when the "\n" follows it.
    struct Line: Equatable, Sendable {
        let text: String
        let ended: Bool

        static func == (left: Line, right: Line) -> Bool {
            left.ended == right.ended && left.text.utf8.elementsEqual(right.text.utf8)
        }
    }

    /// What the diff does with one line: keep it (old and new index), delete an old line, insert a new one.
    enum Step: Equatable, Sendable {
        case keep(Int, Int), delete(Int), insert(Int)

        var usesOld: Bool {
            if case .insert = self { return false }
            return true
        }

        var usesNew: Bool {
            if case .delete = self { return false }
            return true
        }
    }

    static let noNewline = "\\ No newline at end of file"
    /// Past this many differences the diff stops looking for the shortest one and replaces
    /// the whole middle (still correct, only longer).
    static let maxDistance = 1_000

    static func lines(_ text: String) -> [Line] {
        var pieces = text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        // "a\n" splits into "a" and "": the empty piece is the end, not a line.
        let ended = pieces.last == ""
        if ended { pieces.removeLast() }
        return pieces.enumerated().map { Line(text: $1, ended: ended || $0 < pieces.count - 1) }
    }

    /// The whole diff with every line as it is.
    static func make(old: String, new: String, path: String, context: Int = 3) -> String {
        render(old: old, new: new, path: path, context: context) { _, text in text }
    }

    /// The diff, with each unchanged line drawn by `shown` (its index in the old file and its text).
    static func render(
        old: String, new: String, path: String, context: Int = 3, shown: (Int, String) -> String
    ) -> String {
        let before = lines(old), after = lines(new)
        var output = "--- \(path)\n+++ \(path)\n"
        let steps = steps(before, after)
        for hunk in hunks(steps, context: context) {
            output += header(steps, hunk)
            for step in steps[hunk] {
                switch step {
                case .keep(let index, _): output += line(" ", shown(index, before[index].text), before[index].ended)
                case .delete(let index): output += line("-", before[index].text, before[index].ended)
                case .insert(let index): output += line("+", after[index].text, after[index].ended)
                }
            }
        }
        return output
    }

    /// The old lines a change deletes and the new lines it inserts, by index.
    static func changed(old: String, new: String) -> (deleted: [Int], inserted: [Int]) {
        var deleted: [Int] = [], inserted: [Int] = []
        for step in steps(lines(old), lines(new)) {
            if case .delete(let index) = step { deleted.append(index) }
            if case .insert(let index) = step { inserted.append(index) }
        }
        return (deleted, inserted)
    }

    private static func line(_ mark: String, _ text: String, _ ended: Bool) -> String {
        mark + text + "\n" + (ended ? "" : noNewline + "\n")
    }

    /// `@@ -start,count +start,count @@`: the lines before the hunk on each side are the
    /// steps before it that use that side. An empty side names the line before it, as
    /// `diff -u` does.
    private static func header(_ steps: [Step], _ hunk: ClosedRange<Int>) -> String {
        let before = steps[..<hunk.lowerBound], inside = steps[hunk]
        let oldStart = before.filter(\.usesOld).count, newStart = before.filter(\.usesNew).count
        return "@@ -\(range(oldStart, inside.filter(\.usesOld).count)) +\(range(newStart, inside.filter(\.usesNew).count)) @@\n"
    }

    private static func range(_ start: Int, _ count: Int) -> String {
        count == 0 ? "\(start),0" : count == 1 ? "\(start + 1)" : "\(start + 1),\(count)"
    }

    // MARK: - Hunks

    /// The changes with `context` unchanged lines around each; changes closer than twice
    /// that share a hunk.
    static func hunks(_ steps: [Step], context: Int) -> [ClosedRange<Int>] {
        let changes = steps.indices.filter { !(steps[$0].usesOld && steps[$0].usesNew) }
        var hunks: [ClosedRange<Int>] = []
        for index in changes {
            let range = max(0, index - context)...min(steps.count - 1, index + context)
            if let last = hunks.last, range.lowerBound <= last.upperBound + 1 {
                hunks[hunks.count - 1] = last.lowerBound...range.upperBound
            } else {
                hunks.append(range)
            }
        }
        return hunks
    }

    // MARK: - Steps

    /// The steps from `old` to `new`: the common start and end are kept, the middle is the
    /// shortest edit script (Myers) within `maxDistance`, else all of it replaced.
    static func steps(_ old: [Line], _ new: [Line]) -> [Step] {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let middleOld = Array(old[prefix..<(old.count - suffix)]), middleNew = Array(new[prefix..<(new.count - suffix)])
        let middle = shortest(middleOld, middleNew) ?? (middleOld.indices.map(Step.delete) + middleNew.indices.map(Step.insert))
        let shifted = middle.map { step -> Step in
            switch step {
            case .keep(let old, let new): .keep(old + prefix, new + prefix)
            case .delete(let old): .delete(old + prefix)
            case .insert(let new): .insert(new + prefix)
            }
        }
        let tail = (0..<suffix).map { Step.keep(old.count - suffix + $0, new.count - suffix + $0) }
        return (0..<prefix).map { Step.keep($0, $0) } + shifted + tail
    }

    /// Myers' greedy shortest edit script; nil past `maxDistance`. Each round keeps only
    /// the diagonals it can reach, so memory grows with the square of the distance.
    private static func shortest(_ old: [Line], _ new: [Line]) -> [Step]? {
        let total = old.count + new.count
        guard total > 0 else { return [] }
        var frontier = [0, 0, 0]   // diagonals -1...1 before round 0
        var trace: [[Int]] = []
        for distance in 0...min(total, maxDistance) {
            trace.append(frontier)
            var next = [Int](repeating: 0, count: 2 * distance + 3)
            for diagonal in stride(from: -distance, through: distance, by: 2) {
                let down = diagonal == -distance
                    || (diagonal != distance && frontier[diagonal - 1 + distance] < frontier[diagonal + 1 + distance])
                var x = down ? frontier[diagonal + 1 + distance] : frontier[diagonal - 1 + distance] + 1
                var y = x - diagonal
                while x < old.count, y < new.count, old[x] == new[y] {
                    x += 1
                    y += 1
                }
                next[diagonal + distance + 1] = x
                if x >= old.count, y >= new.count {
                    return backtrack(trace, old.count, new.count)
                }
            }
            frontier = next
        }
        return nil
    }

    private static func backtrack(_ trace: [[Int]], _ oldCount: Int, _ newCount: Int) -> [Step] {
        var x = oldCount, y = newCount
        var steps: [Step] = []
        for distance in stride(from: trace.count - 1, through: 0, by: -1) {
            let frontier = trace[distance]
            let diagonal = x - y
            let offset = distance  // frontier of round `distance` covers diagonals -distance-1...distance+1
            let down = diagonal == -distance
                || (diagonal != distance && frontier[diagonal - 1 + offset] < frontier[diagonal + 1 + offset])
            let previous = down ? diagonal + 1 : diagonal - 1
            let previousX = distance == 0 ? 0 : frontier[previous + offset]
            let previousY = previousX - previous
            while x > previousX, y > previousY {
                steps.append(.keep(x - 1, y - 1))
                x -= 1
                y -= 1
            }
            if distance > 0 {
                steps.append(x == previousX ? .insert(y - 1) : .delete(x - 1))
            }
            x = previousX
            y = previousY
        }
        return steps.reversed()
    }
}

// MARK: - Replaying

extension UnifiedDiff {
    /// The new file: `diff` (as `render` made it from `old`) replayed on `old`. Unchanged
    /// lines are copied from `old`, never taken from the diff (they may be redacted there);
    /// each deleted line must be exactly the old line. Nil when the diff does not fit `old`.
    static func apply(_ diff: String, to old: String) -> String? {
        let source = lines(old)
        var body = diff.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard body.count >= 2, body[0].hasPrefix("--- "), body[1].hasPrefix("+++ "), body.last == "" else { return nil }
        body = Array(body[2..<(body.count - 1)])
        var output: [Line] = []
        var next = 0
        var index = 0
        while index < body.count {
            guard let (oldStart, oldCount, newCount) = parseHeader(body[index]) else { return nil }
            let first = oldCount == 0 ? oldStart : oldStart - 1
            guard first >= next, first <= source.count else { return nil }
            output += source[next..<first]
            next = first
            index += 1
            var used = (old: 0, new: 0)
            var previous: Character?
            while index < body.count, !body[index].hasPrefix("@@") {
                guard step(body[index], after: previous, source: source, next: &next, output: &output, used: &used) else {
                    return nil
                }
                previous = body[index].first
                index += 1
            }
            guard used.old == oldCount, used.new == newCount else { return nil }
        }
        output += source[next...]
        return output.map { $0.text + ($0.ended ? "\n" : "") }.joined()
    }

    /// One body line of a hunk.
    private static func step(
        _ line: String, after previous: Character?, source: [Line], next: inout Int, output: inout [Line],
        used: inout (old: Int, new: Int)
    ) -> Bool {
        let text = String(line.dropFirst())
        switch line.first {
        case " ":
            guard next < source.count else { return false }
            output.append(source[next])
            next += 1
            used = (used.old + 1, used.new + 1)
        case "-":
            guard next < source.count, source[next].text.utf8.elementsEqual(text.utf8) else { return false }
            next += 1
            used.old += 1
        case "+":
            output.append(Line(text: text, ended: true))
            used.new += 1
        case "\\" where line == noNewline:
            // Only an inserted line takes its end from the diff; the others are the old file's.
            if previous == "+" {
                output[output.count - 1] = Line(text: output[output.count - 1].text, ended: false)
            }
        default:
            return false
        }
        return true
    }

    private static let headerPattern = try! NSRegularExpression(pattern: #"^@@ -(\d{1,7})(?:,(\d{1,7}))? \+(\d{1,7})(?:,(\d{1,7}))? @@$"#)

    /// The old start, the old count and the new count of a hunk header.
    private static func parseHeader(_ line: String) -> (Int, Int, Int)? {
        let text = line as NSString
        // Groups 1 and 3 are always there in a match, and every group is 1 to 7 digits.
        guard let match = headerPattern.firstMatch(in: line, range: NSRange(location: 0, length: text.length)),
              let oldStart = Int(text.substring(with: match.range(at: 1)))
        else { return nil }
        func number(_ group: Int) -> Int? {
            let range = match.range(at: group)
            return range.location == NSNotFound ? nil : Int(text.substring(with: range))
        }
        return (oldStart, number(2) ?? 1, number(4) ?? 1)
    }
}
