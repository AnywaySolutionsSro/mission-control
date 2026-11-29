import Foundation
import MCProtocol

/// Literals for `JSONValue`, so tests write protocol lines as Swift literals:
/// `["id": 0, "result": ["decision": "accept"]]`. Test-only: Sources build values by case.
/// F3 owns the shared copy (`Support/JSONValue+Literals.swift`); this one is deleted when F3
/// merges. No nil literal, so nothing here depends on one.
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
