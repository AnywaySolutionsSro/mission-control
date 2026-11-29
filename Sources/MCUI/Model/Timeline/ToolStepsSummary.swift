import Foundation
import MCProtocol

/// How a conversation shows its runs of tool calls: one quiet line each, or every call.
public enum ToolStepsChoice: String, CaseIterable, Identifiable, Sendable {
    case collapsed, expanded

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .collapsed: "Collapsed"
        case .expanded: "Expanded"
        }
    }

    public var symbol: String {
        switch self {
        case .collapsed: "rectangle.compress.vertical"
        case .expanded: "rectangle.expand.vertical"
        }
    }

    var expandsByDefault: Bool { self == .expanded }
}

/// Which tool strips are open: the setting's default, unless the user toggled a strip.
public struct StripExpansion: Hashable, Sendable {
    public let expandsByDefault: Bool
    /// The strips the user opened (true) or folded (false), by strip id.
    public let overrides: [String: Bool]

    public init(expandsByDefault: Bool, overrides: [String: Bool] = [:]) {
        self.expandsByDefault = expandsByDefault
        self.overrides = overrides
    }

    public static let collapsed = StripExpansion(expandsByDefault: false)
    public static let expanded = StripExpansion(expandsByDefault: true)

    public func isExpanded(_ stripId: String) -> Bool {
        overrides[stripId] ?? expandsByDefault
    }

    /// The same, with `stripId` flipped.
    public func toggling(_ stripId: String) -> StripExpansion {
        StripExpansion(
            expandsByDefault: expandsByDefault,
            overrides: overrides.merging([stripId: !isExpanded(stripId)]) { $1 })
    }
}

/// A tool strip's quiet line: "Working · 4 steps" while a call runs, else "4 steps",
/// with failures and the edits' line counts after it. Calls made under a call (a
/// subagent's work) count as steps, run, fail and edit like the others. Calls the store
/// forgot still count as steps and as failures; the store forgets running calls last, so
/// "Working" follows the calls kept.
public struct ToolStepsSummary: Hashable, Sendable {
    public let steps: Int
    public let isRunning: Bool
    public let failed: Int
    /// Lines added and removed by the strip's edits, and the files they touched (nil: no edits).
    public let edits: Edits?

    public struct Edits: Hashable, Sendable {
        public let added: Int
        public let removed: Int
        public let files: Int
    }

    public init(_ calls: [ToolCallRow]) {
        let all = calls.flatMap { [$0] + $0.children }
        steps = calls.reduce(0) { $0 + $1.stepCount }
        isRunning = all.contains { $0.status == .running }
        failed = all.filter { $0.status == .failed }.count + calls.reduce(0) { $0 + $1.hiddenFailed }
        let changes = all.filter(ToolText.isEdit)
        edits = changes.isEmpty ? nil : Edits(
            added: changes.reduce(0) { $0 + ($1.linesAdded ?? 0) },
            removed: changes.reduce(0) { $0 + ($1.linesRemoved ?? 0) },
            files: Set(changes.map { $0.filePath ?? $0.id }).count)
    }

    /// "Working · 4 steps" or "4 steps".
    public var head: String {
        let count = "\(steps) \(steps == 1 ? "step" : "steps")"
        return isRunning ? "Working · \(count)" : count
    }

    /// "1 failed", or nil.
    public var failure: String? {
        failed > 0 ? "\(failed) failed" : nil
    }

    /// "+12 −4 in 2 files", or nil.
    public var editText: String? {
        edits.map { "+\($0.added) −\($0.removed) in \($0.files) \($0.files == 1 ? "file" : "files")" }
    }

    /// The whole line, as read aloud and in tests.
    public var text: String {
        [head, failure, editText].compactMap { $0 }.joined(separator: " · ")
    }
}
