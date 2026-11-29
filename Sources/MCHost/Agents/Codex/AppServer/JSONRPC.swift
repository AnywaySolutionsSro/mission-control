import Foundation
import MCProtocol

/// A JSON-RPC request id. app-server numbers its own requests; Octopod numbers its own.
enum JSONRPCID: Hashable, Sendable {
    case number(Int64), string(String)

    /// 2^53: from here on a JSON double no longer holds every integer, so ids stop below it.
    static let exactIntegerLimit = 9_007_199_254_740_992.0

    /// An integer below 2^53 or a string of at most `WireField.maxIdBytes`; anything else
    /// (a fraction, a bool, null, a huge number, an empty or over-long string) is no id.
    static func decode(_ value: JSONValue?) -> JSONRPCID? {
        switch value {
        case .string(let text): WireField.boundedId(text).map(JSONRPCID.string)
        case .number(let number): WireField.integer(number).map { .number(Int64($0)) }
        default: nil
        }
    }
}

/// One line of app-server's stdio (spec §4.3). It speaks JSON-RPC 2.0 without the `jsonrpc`
/// member. Every inbound line is untrusted: a line that is not exactly one of the four shapes
/// decodes to `nil` and is dropped by the caller.
enum JSONRPCMessage: Sendable, Equatable {
    case request(id: JSONRPCID, method: String, params: JSONValue), notification(method: String, params: JSONValue)
    case result(id: JSONRPCID, JSONValue), error(id: JSONRPCID?, code: Int, message: String)

    /// The transport already drops longer lines (8 MiB); this is the decoder's own bound.
    static let maxLineBytes = 8 * 1_024 * 1_024

    /// The notification that completes the handshake, after `initialize` has answered.
    static let initialized = JSONRPCMessage.notification(method: "initialized", params: .null)

    /// A request Octopod sends: only a `CodexMethod` can name one (spec §7.2).
    static func request(id: JSONRPCID, _ method: CodexMethod) -> JSONRPCMessage {
        .request(id: id, method: method.name, params: method.params())
    }

    static func decode(_ line: Data) -> JSONRPCMessage? {
        guard line.count <= maxLineBytes,
              case .object(let members)? = try? JSONDecoder().decode(JSONValue.self, from: line)
        else { return nil }
        if let method = members["method"] {
            // A call never carries a response's members.
            guard members["result"] == nil, members["error"] == nil else { return nil }
            return call(method: method, members: members)
        }
        return response(members)
    }

    /// A request when it has an id, a notification when it has none.
    private static func call(method: JSONValue, members: [String: JSONValue]) -> JSONRPCMessage? {
        guard case .string(let name) = method else { return nil }
        let params = members["params"] ?? .null
        guard let rawId = members["id"] else { return .notification(method: name, params: params) }
        return JSONRPCID.decode(rawId).map { .request(id: $0, method: name, params: params) }
    }

    /// Exactly one of `result` and `error`. Only an error may lack its id (JSON-RPC parse errors).
    private static func response(_ members: [String: JSONValue]) -> JSONRPCMessage? {
        let rawId = members["id"] ?? .null
        let id = JSONRPCID.decode(rawId)
        switch (members["result"], members["error"]) {
        case (let result?, nil):
            return id.map { .result(id: $0, result) }
        case (nil, let error?):
            guard id != nil || rawId == .null,
                  case .number(let rawCode)? = error["code"], let code = WireField.integer(rawCode),
                  case .string(let message)? = error["message"]
            else { return nil }
            return .error(id: id, code: code, message: message)
        default:
            return nil
        }
    }

    /// One line for app-server's stdin, without the newline (the transport adds it). Keys are
    /// sorted, so the same message is always the same bytes. Nil when a value has no JSON form
    /// (an infinite number): such a message is never sent.
    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(Envelope(message: self))
    }
}

/// The wire form of a message. Ids are written as integers, so no digit is lost to a double.
private struct Envelope: Encodable {
    let message: JSONRPCMessage

    private enum Key: String, CodingKey { case id, method, params, result, error, code, message }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch message {
        case .request(let id, let method, let params):
            try Self.encode(id, in: &container)
            try container.encode(method, forKey: .method)
            if params != .null { try container.encode(params, forKey: .params) }
        case .notification(let method, let params):
            try container.encode(method, forKey: .method)
            if params != .null { try container.encode(params, forKey: .params) }
        case .result(let id, let result):
            try Self.encode(id, in: &container)
            try container.encode(result, forKey: .result)
        case .error(let id, let code, let text):
            try Self.encode(id, in: &container)
            var error = container.nestedContainer(keyedBy: Key.self, forKey: .error)
            try error.encode(code, forKey: .code)
            try error.encode(text, forKey: .message)
        }
    }

    private static func encode(_ id: JSONRPCID?, in container: inout KeyedEncodingContainer<Key>) throws {
        switch id {
        case .number(let number): try container.encode(number, forKey: .id)
        case .string(let text): try container.encode(text, forKey: .id)
        case nil: try container.encodeNil(forKey: .id)
        }
    }
}
