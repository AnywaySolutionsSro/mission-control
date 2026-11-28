import Foundation
import Testing
@testable import MCProtocol

@Suite struct JSONValueTests {
    private func decode(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    @Test func decodesNestedObjectsAndNumbers() throws {
        let value = try decode(#"{"a":{"b":[1,2.5,-3e2]},"c":"x","d":true,"e":null}"#)
        #expect(value == .object([
            "a": .object(["b": .array([.number(1), .number(2.5), .number(-300)])]),
            "c": .string("x"),
            "d": .bool(true),
            "e": .null,
        ]))
        #expect(value["a"]?["b"] == .array([.number(1), .number(2.5), .number(-300)]))
        #expect(value["c"]?.stringValue == "x")
        #expect(value["missing"] == nil)
        #expect(value["d"]?.stringValue == nil)
    }

    @Test func subscriptOnNonObjectIsNil() {
        #expect(JSONValue.array([.null])["a"] == nil)
        #expect(JSONValue.string("a")["a"] == nil)
    }

    @Test(arguments: [
        JSONValue.null,
        .bool(false),
        .number(3.25),
        .string("é\"\n"),
        .array([.null, .bool(true)]),
        .object(["k": .array([.number(0)])]),
    ])
    func roundTrips(_ value: JSONValue) throws {
        let data = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(JSONValue.self, from: data) == value)
    }
}

@Suite struct JSONValueHostileInputTests {
    @Test func deeplyNestedInputThrowsInsteadOfCrashing() {
        let depth = LineCodec.maxLineBytes / 2
        let line = Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
        #expect(throws: (any Error).self) {
            try LineCodec.decode(JSONValue.self, from: line)
        }
    }
}
