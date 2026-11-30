import Foundation
import MCProtocol

/// One streamed Messages API answer (`"stream": true`), read line by line from its
/// server-sent events and put back together as the `MessagesResponse` the agent reads. Its
/// text comes out as it arrives, for the thread's draft. Everything in it is untrusted and
/// bounded: the bytes read, the number of content blocks, and each tool input's JSON.
///
/// Only `data:` lines are read; their `type` says what they carry. An `error` event, a block
/// out of range, or a stream past its bounds ends it with a `Failure`. An `error` event of a
/// rate limit or an overload is `rateLimited`, so it backs off like a 429 or 529; anything
/// else is `badResponse`. What such a request is charged is the client's (`StreamCharge`).
struct MessagesStream: Sendable {
    struct Failure: Error, Equatable {
        let error: AnthropicError

        init(reason: String) {
            error = .badResponse(reason)
        }

        init(_ error: AnthropicError) {
            self.error = error
        }
    }

    /// The `error` event types that mean "back off".
    static let backOffErrors: Set<String> = ["rate_limit_error", "overloaded_error"]

    /// Content blocks one answer may have.
    static let maxBlocks = 64

    private enum Block {
        case text
        case tool(id: JSONValue, name: JSONValue)
        case other(JSONValue)
    }

    private var blocks: [Int: Block] = [:]
    /// Each text block's text and each tool block's input JSON so far, grown in place.
    private var parts: [Int: String] = [:]
    private var bytes = 0
    private var started = false
    /// `message_start` carried a numeric `input_tokens`; `message_delta` carried a numeric
    /// `output_tokens` (the answer's final count).
    private var knowsInput = false
    private var knowsOutput = false
    private var stopReason: String?
    private var usage: JSONValue = .object([:])

    /// Reads one line; returns the text it adds to the answer, if any.
    mutating func read(_ line: String) throws -> String? {
        bytes += line.utf8.count + 1
        guard bytes <= AnthropicClient.maxResponseBytes else { throw Failure(reason: "response too large") }
        guard line.hasPrefix("data:") else { return nil }
        guard let event = try? JSONDecoder().decode(JSONValue.self, from: Data(line.dropFirst(5).utf8)) else {
            throw Failure(reason: "not a Messages API event")
        }
        switch event["type"]?.stringValue {
        case "message_start":
            started = true
            knowsInput = Self.isCount(event["message"]?["usage"]?["input_tokens"])
            merge(event["message"]?["usage"])
        case "content_block_start":
            try start(event)
        case "content_block_delta":
            return try delta(event)
        case "message_delta":
            stopReason = event["delta"]?["stop_reason"]?.stringValue ?? stopReason
            knowsOutput = knowsOutput || Self.isCount(event["usage"]?["output_tokens"])
            merge(event["usage"])
        case "error":
            if let type = event["error"]?["type"]?.stringValue, Self.backOffErrors.contains(type) { throw Failure(.rateLimited) }
            throw Failure(reason: "the stream ended with an error")
        default:
            // `ping`, `content_block_stop`, `message_stop` and kinds added later carry nothing to keep.
            break
        }
        return nil
    }

    /// The usage the stream has reported so far; nil unless `message_start` gave the input count.
    var reported: SupervisorUsage? {
        knowsInput ? AnthropicClient.usage(usage) : nil
    }

    /// What this stream is charged if it ends here without its whole answer: exactly what it
    /// reported once `message_delta` gave the final output count; its input with the
    /// worst-case output before that; its reservation without an input count.
    var cutCharge: StreamCharge {
        guard let reported else { return .reservation }
        return knowsOutput ? .usage(reported) : .input(reported)
    }

    private static func isCount(_ value: JSONValue?) -> Bool {
        if case .number? = value { true } else { false }
    }

    /// The whole answer, once the stream has ended.
    func response() -> Result<MessagesResponse, AnthropicError> {
        guard started, let stopReason else { return .failure(.badResponse("the stream ended early")) }
        var content: [JSONValue] = []
        for index in blocks.keys.sorted() {
            let part = parts[index] ?? ""
            switch blocks[index]! {
            case .text:
                content.append(.object(["type": .string("text"), "text": .string(part)]))
            case .tool(let id, let name):
                let source = part.isEmpty ? "{}" : part
                guard let input = try? JSONDecoder().decode(JSONValue.self, from: Data(source.utf8)) else {
                    return .failure(.badResponse("a tool's input was not JSON"))
                }
                content.append(.object(["type": .string("tool_use"), "id": id, "name": name, "input": input]))
            case .other(let block):
                content.append(block)
            }
        }
        let body: JSONValue = .object([
            "content": .array(content), "stop_reason": .string(stopReason), "usage": usage,
        ])
        // The counts are read exactly as a whole answer's are.
        return AnthropicClient.parse(try! JSONEncoder().encode(body))
    }

    private mutating func start(_ event: JSONValue) throws {
        let index = try self.index(event)
        let block = event["content_block"] ?? .null
        switch block["type"]?.stringValue {
        case "text":
            blocks[index] = .text
            parts[index] = block["text"]?.stringValue ?? ""
        case "tool_use":
            blocks[index] = .tool(id: block["id"] ?? .string(""), name: block["name"] ?? .string(""))
            parts[index] = ""
        default:
            blocks[index] = .other(block)
        }
    }

    private mutating func delta(_ event: JSONValue) throws -> String? {
        let index = try self.index(event)
        let delta = event["delta"] ?? .null
        switch (blocks[index], delta["type"]?.stringValue) {
        case (.text?, "text_delta"):
            let more = delta["text"]?.stringValue ?? ""
            parts[index, default: ""] += more
            return more.isEmpty ? nil : more
        case (.tool?, "input_json_delta"):
            parts[index, default: ""] += delta["partial_json"]?.stringValue ?? ""
            return nil
        default:
            throw Failure(reason: "a delta for no block of its kind")
        }
    }

    private func index(_ event: JSONValue) throws -> Int {
        guard case .number(let number)? = event["index"], number >= 0, number < Double(Self.maxBlocks),
              number == number.rounded()
        else { throw Failure(reason: "a block out of range") }
        return Int(number)
    }

    /// The usage counts an event carries; a later count replaces an earlier one.
    private mutating func merge(_ more: JSONValue?) {
        guard case .object(let fields)? = more, case .object(var current) = usage else { return }
        for (key, value) in fields { current[key] = value }
        usage = .object(current)
    }
}
