import Foundation
import MCProtocol

/// Reads the free-form JSON parts of rollout items: MCP arguments and results, search
/// results, and durations.
enum CodexJSON {
    /// `value` as compact JSON with sorted keys.
    static func compact(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// An MCP result's text and whether it is an error. Accepts the plain
    /// `{content, structuredContent, isError}` form and the `{Ok: …}` / `{Err: …}` form.
    static func mcpResult(_ result: JSONValue?) -> (text: String?, isError: Bool) {
        guard let result else { return (nil, false) }
        if let error = result["Err"] {
            return (error.stringValue ?? compact(error), true)
        }
        let body = result["Ok"] ?? result
        return (contentText(body), body["isError"] == .bool(true))
    }

    /// `[{title, url}]` → one `title — url` line per result.
    static func searchResults(_ results: JSONValue?) -> String? {
        guard case .array(let entries) = results else { return nil }
        return entries.map { entry in
            [entry["title"]?.stringValue, entry["url"]?.stringValue].compactMap { $0 }.joined(separator: " — ")
        }.joined(separator: "\n")
    }

    /// The text parts of `content`, or the whole body as JSON when it has none.
    private static func contentText(_ body: JSONValue) -> String {
        if case .array(let parts) = body["content"] {
            let texts = parts.compactMap { $0["text"]?.stringValue }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        return compact(body)
    }
}

/// Converts rollout times to milliseconds, rejecting values no real call can have.
enum CodexTime {
    /// A week: longer durations are garbage, not a call.
    static let maxMilliseconds = 7.0 * 24 * 3600 * 1000

    /// `{secs, nanos}` → milliseconds.
    static func milliseconds(_ duration: JSONValue?) -> Int? {
        guard case .number(let secs) = duration?["secs"] else { return nil }
        var nanos = 0.0
        if case .number(let value) = duration?["nanos"] { nanos = value }
        return bounded(secs * 1000 + nanos / 1_000_000)
    }

    static func elapsed(from start: Double?, to end: Double?) -> Int? {
        guard let start, let end else { return nil }
        return bounded(end - start)
    }

    private static func bounded(_ value: Double) -> Int? {
        guard value.isFinite, value >= 0, value <= maxMilliseconds else { return nil }
        return Int(value)
    }
}
