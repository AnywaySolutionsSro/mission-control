import Foundation
import MCProtocol

/// The one-line capsule text and file path of a Claude Code tool call, from its input.
enum ClaudeToolSummary {
    static let maxSummaryLength = 200
    static let maxNameLength = 128
    static let maxPathLength = 1024
    static let fallbackName = "tool"
    /// Input read before sanitizing; enough for any summary, and bounded for huge inputs.
    private static let maxRawLength = 4 * maxSummaryLength
    private static let maxURLLength = 2048
    private static let mcpPrefix = "mcp__"

    private static let pathKeys: [String: String] = [
        "Read": "file_path", "Write": "file_path", "Edit": "file_path",
        "MultiEdit": "file_path", "NotebookEdit": "notebook_path",
    ]
    private static let summaryKeys: [String: String] = [
        "Grep": "pattern", "Glob": "pattern", "LS": "path", "WebSearch": "query",
        "Agent": "description", "Task": "description", "Skill": "skill",
    ]

    /// The tool's name for display: sanitized, never empty.
    static func displayName(_ rawName: String) -> String {
        let name = TextSanitizer.plain(rawName, maxLength: maxNameLength)
        return name.isEmpty ? fallbackName : name
    }

    static func summary(toolName rawName: String, input: ClaudeJSON.Object) -> String {
        let raw = rawSummary(toolName: rawName, input: input) ?? rawName
        let summary = TextSanitizer.plain(String(raw.prefix(maxRawLength)), maxLength: maxSummaryLength)
        return summary.isEmpty ? displayName(rawName) : summary
    }

    /// For a `Bash` call: whether `summary` is its whole command (`CommandSummary`); nil for
    /// every other tool.
    static func summaryIsWhole(toolName rawName: String, input: ClaudeJSON.Object, summary: String) -> Bool? {
        guard rawName == "Bash" else { return nil }
        return (input["command"] as? String).map { CommandSummary.isWhole($0, summary: summary) } ?? false
    }

    static func filePath(toolName rawName: String, input: ClaudeJSON.Object) -> String? {
        guard let key = pathKeys[rawName], let path = input[key] as? String else { return nil }
        let sanitized = TextSanitizer.plain(String(path.prefix(maxPathLength)), maxLength: maxPathLength)
        return sanitized.isEmpty ? nil : sanitized
    }

    private static func rawSummary(toolName: String, input: ClaudeJSON.Object) -> String? {
        if let key = pathKeys[toolName] ?? summaryKeys[toolName] {
            return input[key] as? String
        }
        switch toolName {
        case "Bash":
            return firstLine(input["command"])
        case "WebFetch":
            return (input["url"] as? String).map(urlSummary)
        case "AskUserQuestion":
            let first = (input["questions"] as? [Any])?.first as? ClaudeJSON.Object
            return first?["question"] as? String
        default:
            return mcpSummary(toolName)
        }
    }

    private static func firstLine(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let head = text.prefix(maxRawLength)
        return head.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    /// `host/path` of a URL; the raw text when it does not parse as one with a host.
    private static func urlSummary(_ url: String) -> String {
        let bounded = String(url.prefix(maxURLLength))
        guard let components = URLComponents(string: bounded), let host = components.host, !host.isEmpty
        else { return bounded }
        return host + components.path
    }

    /// `server · tool` for `mcp__server__tool`; `nil` for any other name.
    private static func mcpSummary(_ name: String) -> String? {
        guard name.hasPrefix(mcpPrefix) else { return nil }
        let rest = name.dropFirst(mcpPrefix.count)
        guard let separator = rest.range(of: "__") else { return nil }
        return "\(rest[..<separator.lowerBound]) · \(rest[separator.upperBound...])"
    }
}
