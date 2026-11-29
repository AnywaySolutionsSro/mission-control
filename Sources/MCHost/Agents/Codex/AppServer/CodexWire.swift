import Foundation
import MCProtocol

// The hand-written subset of the app-server schema that Octopod uses (codex-cli 0.172,
// `scripts/codex-subset.txt`). Inbound decoding is tolerant: a missing optional field is nil,
// an unknown enum value is `.unknown`, and a value of the wrong type counts as missing.

/// `approvalPolicy`. Octopod sends only these two: `untrusted` and the granular form are not cases.
enum CodexApprovalPolicy: String, Sendable, Equatable {
    case onRequest = "on-request", never

    var json: JSONValue { .string(rawValue) }
}

/// A thread's `sandbox` (`thread/start`, `thread/resume`). `danger-full-access` is not a case.
enum CodexSandboxMode: String, Sendable, Equatable {
    case readOnly = "read-only", workspaceWrite = "workspace-write"

    var json: JSONValue { .string(rawValue) }
}

/// A turn's `sandboxPolicy`. `dangerFullAccess` and `externalSandbox` are not cases.
enum CodexSandboxPolicy: Sendable, Equatable {
    case readOnly(network: Bool), workspaceWrite(network: Bool)

    var json: JSONValue {
        switch self {
        case .readOnly(let network): .object(["type": .string("readOnly"), "networkAccess": .bool(network)])
        case .workspaceWrite(let network): .object(["type": .string("workspaceWrite"), "networkAccess": .bool(network)])
        }
    }
}

/// A turn's `collaborationMode.mode`: `default` or `plan`. It is sticky in Codex, so every
/// turn sends it (spec §4.3).
struct CodexCollaboration: Sendable, Equatable {
    let mode: String

    static let standard = CodexCollaboration(mode: "default")
    static let plan = CodexCollaboration(mode: "plan")
}

/// One part of a user message (`UserInput`), sent in turns and read back in `userMessage` items.
enum CodexInput: Sendable, Equatable {
    case text(String), localImage(path: String), skill(name: String, path: String), mention(name: String, path: String)

    var json: JSONValue {
        switch self {
        case .text(let text): .object(["type": .string("text"), "text": .string(text), "text_elements": .array([])])
        case .localImage(let path): .object(["type": .string("localImage"), "path": .string(path)])
        case .skill(let name, let path): .object(["type": .string("skill"), "name": .string(name), "path": .string(path)])
        case .mention(let name, let path): .object(["type": .string("mention"), "name": .string(name), "path": .string(path)])
        }
    }

    /// Nil for a kind Octopod does not show (`image` by URL, audio) or a part missing its fields.
    static func decode(_ value: JSONValue) -> CodexInput? {
        let path = WireField.string(value, "path")
        switch WireField.string(value, "type") {
        case "text": return WireField.string(value, "text").map(CodexInput.text)
        case "localImage": return path.map { .localImage(path: $0) }
        case "skill": return WireField.named(value).map { .skill(name: $0.name, path: $0.path) }
        case "mention": return WireField.named(value).map { .mention(name: $0.name, path: $0.path) }
        default: return nil
        }
    }
}

/// The `status` of a command, a patch, an MCP call or a subagent call.
enum CodexItemStatus: String, Sendable, Equatable {
    case inProgress, completed, failed, declined, interrupted, unknown

    /// Nil when the field is missing; `.unknown` for a value this version does not know.
    static func decode(_ value: JSONValue?) -> CodexItemStatus? {
        guard case .string(let text)? = value else { return nil }
        return CodexItemStatus(rawValue: text) ?? .unknown
    }
}

/// Typed reads of untrusted JSON: a member of the wrong type reads as missing. Ids and lists
/// are bounded here, so no single line can make the driver hold more than this per field.
enum WireField {
    /// Codex ids are UUIDs and short names; a longer one is not an id.
    static let maxIdBytes = 128
    /// Items, changes, questions and the like past this many are dropped.
    static let maxListCount = 512

    static func string(_ value: JSONValue?, _ key: String) -> String? {
        guard case .string(let text)? = value?[key] else { return nil }
        return text
    }

    /// A string that is there, not empty and at most `maxIdBytes`: what an id must be.
    static func id(_ value: JSONValue?, _ key: String) -> String? {
        string(value, key).flatMap(boundedId)
    }

    static func boundedId(_ text: String) -> String? {
        (1...maxIdBytes).contains(text.utf8.count) ? text : nil
    }

    static func bool(_ value: JSONValue?, _ key: String) -> Bool? {
        guard case .bool(let flag)? = value?[key] else { return nil }
        return flag
    }

    static func int(_ value: JSONValue?, _ key: String) -> Int? {
        guard case .number(let number)? = value?[key] else { return nil }
        return integer(number)
    }

    /// A whole number below 2^53 in size, which a JSON double holds exactly, as an `Int`.
    static func integer(_ number: Double) -> Int? {
        guard number.rounded() == number, abs(number) < JSONRPCID.exactIntegerLimit else { return nil }
        return Int(number)
    }

    /// At most `maxListCount` elements; the rest are dropped.
    static func array(_ value: JSONValue?, _ key: String) -> [JSONValue]? {
        guard case .array(let items)? = value?[key] else { return nil }
        return Array(items.prefix(maxListCount))
    }

    /// `.some(nil)` when the member is missing or null, `.some(object)` for an object, and `nil`
    /// (unreadable) for anything else.
    static func optionalObject(_ value: JSONValue?, _ key: String) -> JSONValue?? {
        switch value?[key] {
        case nil, .null?: .some(nil)
        case .object(let members)?: .some(.object(members))
        default: nil
        }
    }

    /// `.some(nil)` when the member is missing or null, `.some(flag)` for a bool, `nil` otherwise.
    static func optionalBool(_ value: JSONValue?, _ key: String) -> Bool?? {
        switch value?[key] {
        case nil, .null?: .some(nil)
        case .bool(let flag)?: .some(flag)
        default: nil
        }
    }

    /// A member that is there and not null.
    static func value(_ value: JSONValue?, _ key: String) -> JSONValue? {
        guard let member = value?[key], member != .null else { return nil }
        return member
    }

    static func named(_ value: JSONValue) -> (name: String, path: String)? {
        guard let name = string(value, "name"), let path = string(value, "path") else { return nil }
        return (name, path)
    }
}
