import Foundation
import MCProtocol

/// The words a tool capsule and its detail show, as pure functions.
enum ToolText {
    /// The capsule's title: the file for file tools, the command for Bash, else the tool
    /// and its summary (an MCP tool by its last name segment).
    static func title(_ call: ToolCallRow) -> String {
        if let path = call.filePath, !path.isEmpty {
            return isEdit(call) ? fileName(path) : "\(displayName(call.name)) \(fileName(path))"
        }
        let name = call.name == "Bash" && !call.summary.isEmpty ? "" : displayName(call.name)
        return [name, call.summary].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// `mcp__server__tool` reads as `tool`; anything else as itself.
    static func displayName(_ name: String) -> String {
        guard name.hasPrefix("mcp__"), let last = name.components(separatedBy: "__").last, !last.isEmpty else {
            return name
        }
        return last
    }

    static func fileName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// A call that changed a file: it reports added or removed lines.
    static func isEdit(_ call: ToolCallRow) -> Bool {
        call.linesAdded != nil || call.linesRemoved != nil
    }

    /// `+12`, or nil when the call reports no count.
    static func added(_ call: ToolCallRow) -> String? {
        call.linesAdded.map { "+\($0)" }
    }

    /// `−4` (a real minus sign), or nil when the call reports no count.
    static func removed(_ call: ToolCallRow) -> String? {
        call.linesRemoved.map { "−\($0)" }
    }

    /// `38 ms`, `4.2 s`, `1 min 1 s`.
    static func duration(ms: Int) -> String {
        switch ms {
        case ..<1_000: return "\(ms) ms"
        case ..<60_000:
            let tenths = Int((Double(ms) / 100).rounded())
            return "\(tenths / 10).\(tenths % 10) s"
        default:
            let seconds = ms / 1_000
            return "\(seconds / 60) min \(seconds % 60) s"
        }
    }

    static func statusWord(_ status: ToolCall.Status) -> String {
        switch status {
        case .running: "running"
        case .succeeded: "succeeded"
        case .failed: "failed"
        }
    }

    /// The capsule's tooltip: name, summary, and how it went (with the duration once known).
    static func help(_ call: ToolCallRow) -> String {
        let outcome = call.durationMs.map { "\(statusWord(call.status)) in \(duration(ms: $0))" } ?? statusWord(call.status)
        return [call.name, call.summary, outcome].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// One call for VoiceOver: "Edit Hero.vue, 12 added, 4 removed".
    static func accessibilityPhrase(_ call: ToolCallRow) -> String {
        let subject = call.filePath.map(fileName) ?? call.summary
        let head = [call.name, subject].filter { !$0.isEmpty }.joined(separator: " ")
        guard call.status == .succeeded, isEdit(call) else { return "\(head), \(statusWord(call.status))" }
        return "\(head), \(call.linesAdded ?? 0) added, \(call.linesRemoved ?? 0) removed"
    }

    /// The strip for VoiceOver: "Ran 3 tools: Read guard.sh, succeeded; …". Calls made
    /// under a call are counted, and named by their number: "…; 4 more under them".
    static func stripLabel(_ calls: [ToolCallRow]) -> String {
        let total = calls.reduce(0) { $0 + $1.stepCount }
        let noun = total == 1 ? "tool" : "tools"
        let nested = total - calls.count
        let phrases = calls.map(accessibilityPhrase) + (nested > 0 ? ["\(nested) more under them"] : [])
        return "Ran \(total) \(noun): " + phrases.joined(separator: "; ")
    }

    /// What Copy puts on the pasteboard: the detail with real line breaks (the visible
    /// line markers dropped), else the summary.
    static func copyText(_ call: ToolCallRow) -> String {
        guard let detail = call.detail, !detail.isEmpty else { return call.summary }
        return detail.replacingOccurrences(of: CardText.lineBreak, with: "\n")
    }
}

/// One line of a diff-like detail.
struct DiffLine: Hashable, Identifiable {
    enum Kind: Hashable {
        case added, removed, context
    }

    let id: Int
    let kind: Kind
    let text: String

    /// Splits a revealed detail into lines (dropping the visible line markers) and
    /// classifies each by its first character; `+++`/`---` headers are context.
    static func parse(_ detail: String) -> [DiffLine] {
        let marker = CardText.lineBreak.trimmingCharacters(in: .newlines)
        return detail.components(separatedBy: "\n").enumerated().map { index, raw in
            let text = raw.hasSuffix(marker) ? String(raw.dropLast(marker.count)) : raw
            return DiffLine(id: index, kind: kind(of: text), text: text)
        }
    }

    static func kind(of line: String) -> Kind {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .context }
        if line.hasPrefix("+") { return .added }
        if line.hasPrefix("-") { return .removed }
        return .context
    }

    /// True when any line was added or removed.
    static func isDiff(_ lines: [DiffLine]) -> Bool {
        lines.contains { $0.kind != .context }
    }
}
