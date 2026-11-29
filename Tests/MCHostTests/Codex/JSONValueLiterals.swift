import Foundation
import MCProtocol
@testable import MCHost

/// Literals for `JSONValue`, so tests write protocol lines as Swift literals:
/// `["id": 0, "result": ["decision": "accept"]]`. Test-only: Sources build values by case.
extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

/// Reads the Codex wire fixtures in `Fixtures/agentscript/codex/`.
enum CodexFixture {
    static func lines(_ name: String) throws -> [Data] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agentscript/codex/\(name).jsonl")
        let data = try Data(contentsOf: url)
        return data.split(separator: UInt8(ascii: "\n")).map { Data($0) }
    }

    static func messages(_ name: String) throws -> [JSONRPCMessage] {
        try lines(name).compactMap { JSONRPCMessage.decode($0) }
    }
}
