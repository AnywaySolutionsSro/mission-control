import Foundation
import MCProtocol
import Testing

/// Why an `.agentscript` could not be loaded. The format is strict: a fixture that does not
/// parse is a broken test, never a skipped step.
enum AgentScriptError: Error, Equatable {
    /// The fixture file does not exist or is not UTF-8. Carries the fixture's name.
    case unreadable(String)
    /// "line N: what is wrong".
    case invalid(String)
}

/// A recorded conversation with an agent, replayed by `ScriptedTransport` (and by
/// `scripts/fake-agent.py`). JSON Lines, one step per line; the format is described in
/// `Tests/MCHostTests/Fixtures/agentscript/README.md`. Step N is line N of the file.
struct AgentScript: Sendable, Equatable {
    enum Step: Sendable, Equatable {
        case comment(String)
        /// The next client line must contain `pattern`; `capture` binds names to dotted paths.
        case expect(JSONValue, capture: [String: String])
        /// The next client line, unchecked.
        case expectAny(capture: [String: String])
        case send(JSONValue, delayMs: Int)
        case sendRaw(String, delayMs: Int)
        /// The transport reports a dropped line of this many bytes.
        case oversized(bytes: Int, delayMs: Int)
        case exit(Int32, stderr: String)
        case signal(Int32, stderr: String)

        var endsTheProcess: Bool {
            switch self {
            case .exit, .signal: true
            default: false
            }
        }
    }

    /// What every script may name without the test passing it.
    static let defaultVariables = ["SESSION": "00000000-0000-4000-8000-000000000001", "CWD": "/tmp/octopod-scripted"]

    static let fixtureFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/agentscript")

    let steps: [Step]
    let variables: [String: String]

    init(steps: [Step], variables: [String: String] = [:]) {
        self.steps = steps
        self.variables = Self.defaultVariables.merging(variables) { _, given in given }
    }

    /// Parses JSON Lines. A single trailing newline is allowed; any other empty line is not.
    init(jsonLines text: String, variables: [String: String] = [:]) throws {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        let steps = try lines.enumerated().map { index, line in try ScriptParser.step(String(line), line: index + 1) }
        if let end = steps.firstIndex(where: \.endsTheProcess), end < steps.count - 1 {
            throw AgentScriptError.invalid("line \(end + 2): nothing may follow exit or signal")
        }
        self.init(steps: steps, variables: variables)
    }

    /// Loads `Fixtures/agentscript/<name>.agentscript`, such as `claude/handshake`.
    init(fixture name: String, variables: [String: String] = [:]) throws {
        guard name.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }),
              let text = try? String(contentsOf: Self.fixtureFolder.appendingPathComponent(name + ".agentscript"), encoding: .utf8)
        else { throw AgentScriptError.unreadable(name) }
        try self.init(jsonLines: text, variables: variables)
    }

    /// `init(fixture:)` for places that cannot throw: a broken fixture is a test issue and
    /// an empty script.
    static func fixture(_ name: String, variables: [String: String] = [:]) -> AgentScript {
        do {
            return try AgentScript(fixture: name, variables: variables)
        } catch {
            Issue.record("agentscript \(name): \(error)")
            return AgentScript(steps: [], variables: variables)
        }
    }
}

/// Reads one line of the format. Strict: one action per line, known keys only, typed values.
enum ScriptParser {
    static let actions: Set = ["comment", "expect", "expectAny", "send", "sendRaw", "oversized", "exit", "signal"]
    static let modifiers: Set = ["capture", "delayMs", "stderr"]
    static let maxDelayMs = 600_000
    static let maxOversized = 1 << 30

    static func step(_ line: String, line number: Int) throws -> AgentScript.Step {
        func fail(_ message: String) -> AgentScriptError { .invalid("line \(number): \(message)") }
        guard case .object(let members)? = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else {
            throw fail("not a JSON object")
        }
        if let unknown = members.keys.sorted().first(where: { !actions.contains($0) && !modifiers.contains($0) }) {
            throw fail("unknown key \(unknown)")
        }
        let found = members.keys.filter(actions.contains).sorted()
        guard let action = found.first else { throw fail("no action") }
        guard found.count == 1 else { throw fail("more than one action: " + found.joined(separator: ", ")) }
        do {
            try checkModifiers(members, action: action)
            return try build(action, members)
        } catch let message as ParseMessage {
            throw fail(message.text)
        }
    }

    struct ParseMessage: Error { let text: String }

    private static func checkModifiers(_ members: [String: JSONValue], action: String) throws {
        if members["capture"] != nil, !["expect", "expectAny"].contains(action) {
            throw ParseMessage(text: "capture only follows expect or expectAny")
        }
        if members["delayMs"] != nil, !["send", "sendRaw", "oversized"].contains(action) {
            throw ParseMessage(text: "delayMs only goes with send, sendRaw or oversized")
        }
        if members["stderr"] != nil, !["exit", "signal"].contains(action) {
            throw ParseMessage(text: "stderr only goes with exit or signal")
        }
    }

    private static func build(_ action: String, _ members: [String: JSONValue]) throws -> AgentScript.Step {
        let value = members[action] ?? .null
        switch action {
        case "comment": return .comment(try string(value, "comment"))
        case "expect": return .expect(value, capture: try capture(members["capture"]))
        case "expectAny":
            guard value == .bool(true) else { throw ParseMessage(text: "expectAny must be true") }
            return .expectAny(capture: try capture(members["capture"]))
        case "send": return .send(value, delayMs: try delay(members["delayMs"]))
        case "sendRaw": return .sendRaw(try string(value, "sendRaw"), delayMs: try delay(members["delayMs"]))
        case "oversized":
            return .oversized(bytes: try integer(value, "oversized", 1...maxOversized), delayMs: try delay(members["delayMs"]))
        case "exit": return .exit(Int32(try integer(value, "exit", 0...255)), stderr: try stderr(members["stderr"]))
        default: return .signal(Int32(try integer(value, "signal", 1...31)), stderr: try stderr(members["stderr"]))
        }
    }

    private static func string(_ value: JSONValue, _ key: String) throws -> String {
        guard case .string(let text) = value else { throw ParseMessage(text: "\(key) must be a string") }
        return text
    }

    private static func integer(_ value: JSONValue, _ key: String, _ range: ClosedRange<Int>) throws -> Int {
        guard case .number(let number) = value, number.rounded() == number, Double(range.lowerBound) <= number,
              number <= Double(range.upperBound)
        else { throw ParseMessage(text: "\(key) must be an integer from \(range.lowerBound) to \(range.upperBound)") }
        return Int(number)
    }

    private static func delay(_ value: JSONValue?) throws -> Int {
        try value.map { try integer($0, "delayMs", 0...maxDelayMs) } ?? 0
    }

    private static func stderr(_ value: JSONValue?) throws -> String {
        try value.map { try string($0, "stderr") } ?? ""
    }

    private static func capture(_ value: JSONValue?) throws -> [String: String] {
        guard let value else { return [:] }
        guard case .object(let members) = value else { throw ParseMessage(text: "capture must map names to paths") }
        return try members.mapValues { path in
            guard case .string(let text) = path, !text.isEmpty else { throw ParseMessage(text: "capture must map names to paths") }
            return text
        }.filter { name, _ in
            guard ScriptValues.isName(name) else { throw ParseMessage(text: "capture must map names to paths") }
            return true
        }
    }
}

/// Matching client lines against patterns, reading dotted paths, and `${name}` substitution.
enum ScriptMatcher {
    /// Every key of an object pattern is present and matches; arrays match element by
    /// element and have the same length; `"*"` matches any present value.
    static func matches(_ pattern: JSONValue, _ value: JSONValue) -> Bool {
        switch (pattern, value) {
        case (.string("*"), _): return true
        case (.object(let expected), .object(let actual)):
            return expected.allSatisfy { key, sub in actual[key].map { matches(sub, $0) } ?? false }
        case (.array(let expected), .array(let actual)):
            return expected.count == actual.count && zip(expected, actual).allSatisfy(matches)
        default: return pattern == value
        }
    }

    /// `a.b.0.c`: object keys, and array indices for arrays.
    static func value(at path: String, in root: JSONValue) -> JSONValue? {
        path.split(separator: ".", omittingEmptySubsequences: false).reduce(Optional(root)) { node, part in
            switch node {
            case .object(let members)?: members[String(part)]
            case .array(let items)?: Int(part).flatMap { items.indices.contains($0) ? items[$0] : nil }
            default: nil
            }
        }
    }

    /// Compact JSON with sorted keys, for messages.
    static func text(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }
}

/// Variable names and `${name}` substitution. A string that is exactly `${name}` takes the
/// bound value with its type (so a captured numeric id stays a number); inside a longer
/// string the value is spliced in as text.
enum ScriptValues {
    static func isName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || CharacterSet.letters.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
    }

    /// The value with every bound `${name}` replaced, and the names that were not bound.
    static func substitute(_ value: JSONValue, _ bindings: [String: JSONValue]) -> (JSONValue, Set<String>) {
        switch value {
        case .string(let text):
            if text.hasPrefix("${"), text.hasSuffix("}"), let bound = bindings[String(text.dropFirst(2).dropLast())] {
                return (bound, [])
            }
            let (spliced, missing) = substitute(text, bindings)
            return (.string(spliced), missing)
        case .array(let items):
            let parts = items.map { substitute($0, bindings) }
            return (.array(parts.map(\.0)), parts.reduce(into: Set()) { $0.formUnion($1.1) })
        case .object(let members):
            let parts = members.mapValues { substitute($0, bindings) }
            return (.object(parts.mapValues(\.0)), parts.values.reduce(into: Set()) { $0.formUnion($1.1) })
        default:
            return (value, [])
        }
    }

    /// Text with every bound `${name}` spliced in; unbound ones stay as written.
    static func substitute(_ text: String, _ bindings: [String: JSONValue]) -> (String, Set<String>) {
        var result = ""
        var missing: Set<String> = []
        var rest = Substring(text)
        while let open = rest.range(of: "${"), let close = rest[open.upperBound...].firstIndex(of: "}") {
            let name = String(rest[open.upperBound..<close])
            result += rest[..<open.lowerBound]
            if let bound = bindings[name] {
                result += plain(bound)
            } else {
                result += rest[open.lowerBound...close]
                missing.insert(name)
            }
            rest = rest[rest.index(after: close)...]
        }
        return (result + rest, missing)
    }

    /// A bound value as text: strings bare, integral numbers without a fraction.
    static func plain(_ value: JSONValue) -> String {
        switch value {
        case .string(let text): text
        case .number(let number) where number.rounded() == number && abs(number) < 1e15: String(Int64(number))
        default: ScriptMatcher.text(value)
        }
    }
}

// MARK: JSON literals for tests

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByNilLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements) { _, last in last })
    }
}
