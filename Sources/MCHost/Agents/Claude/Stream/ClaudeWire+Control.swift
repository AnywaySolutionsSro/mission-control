import Foundation
import MCProtocol

extension ClaudeInbound {
    /// A request the CLI waits on. Its id must be a short identifier: a request whose id is not
    /// is `unknown`, because it could not be answered safely.
    static func decodeControlRequest(_ value: JSONValue) -> ClaudeInbound? {
        guard let id = ClaudeWireRead.identifier(value["request_id"]), let request = value["request"],
              let subtype = value["request"]?["subtype"]?.stringValue
        else { return nil }
        return .controlRequest(id: id, ClaudeControlRequest(subtype: subtype, request))
    }

    /// The answer to one of Octopod's own requests.
    static func decodeControlResponse(_ value: JSONValue) -> ClaudeInbound? {
        guard let response = value["response"], let id = ClaudeWireRead.identifier(response["request_id"]) else {
            return nil
        }
        switch response["subtype"]?.stringValue {
        case "success":
            return .controlResponse(id: id, .success(ClaudePrivacy.scrubbed(response["response"] ?? .null)))
        case "error":
            let error = ClaudeControlError(
                message: response["error"]?.stringValue ?? "", code: ClaudeWireRead.identifier(response["error_code"]))
            return .controlResponse(id: id, .failure(error))
        default:
            return nil
        }
    }
}

/// What a `control_request` from the CLI asks.
enum ClaudeControlRequest: Sendable, Equatable {
    case canUseTool(ClaudeToolRequest), elicitation(ClaudeElicitation)
    /// Any other subtype, or a known one without the fields it needs (`can_use_tool` without
    /// a tool name). The session never allows one: it answers with an error.
    case other(subtype: String)

    init(subtype: String, _ request: JSONValue) {
        let name = ClaudeWireRead.identifier(.string(subtype)) ?? ClaudeWireRead.invalid
        let known: ClaudeControlRequest? = switch name {
        case "can_use_tool": ClaudeToolRequest(request).map(ClaudeControlRequest.canUseTool)
        case "elicitation": ClaudeElicitation(request).map(ClaudeControlRequest.elicitation)
        default: nil
        }
        self = known ?? .other(subtype: name)
    }
}

/// `can_use_tool`: a permission prompt, an `AskUserQuestion` or an `ExitPlanMode`.
struct ClaudeToolRequest: Sendable, Equatable {
    let toolName: String
    let displayName: String?
    /// The tool's input as the agent wrote it; `.null` when it sent none.
    let input: JSONValue
    let description: String?
    let toolUseId: String?
    /// `permission_suggestions` as sent. Only those with destination `session` may ever be
    /// echoed back (`ClaudeOutbound.allow` filters the rest).
    let suggestions: [JSONValue]
    let blockedPath: String?
    let decisionReason: String?
    /// Set when a subagent asks.
    let agentId: String?

    init?(_ value: JSONValue) {
        guard let toolName = ClaudeWireRead.short(value["tool_name"]) else { return nil }
        self.toolName = toolName
        displayName = ClaudeWireRead.short(value["display_name"])
        input = value["input"] ?? .null
        description = value["description"]?.stringValue
        toolUseId = ClaudeWireRead.identifier(value["tool_use_id"])
        suggestions = ClaudeWireRead.list(value["permission_suggestions"]) { $0 }
        blockedPath = value["blocked_path"]?.stringValue
        decisionReason = value["decision_reason"]?.stringValue
        agentId = ClaudeWireRead.identifier(value["agent_id"])
    }
}

/// `elicitation`: an MCP server asks the user for a form or to open a URL.
struct ClaudeElicitation: Sendable, Equatable {
    let serverName: String
    let message: String
    /// `form` or `url`.
    let mode: String?
    let url: String?
    let elicitationId: String?
    let schema: JSONValue?
    /// The schema's top-level property names in the server's order.
    let propertyOrder: [String]

    init(
        serverName: String, message: String, mode: String?, url: String?, elicitationId: String?, schema: JSONValue?,
        propertyOrder: [String]
    ) {
        self.serverName = serverName
        self.message = message
        self.mode = mode
        self.url = url
        self.elicitationId = elicitationId
        self.schema = schema
        self.propertyOrder = propertyOrder
    }

    init?(_ value: JSONValue) {
        guard let serverName = ClaudeWireRead.short(value["mcp_server_name"]),
              let message = value["message"]?.stringValue
        else { return nil }
        self.init(
            serverName: serverName, message: message, mode: ClaudeWireRead.identifier(value["mode"]),
            url: value["url"]?.stringValue, elicitationId: ClaudeWireRead.identifier(value["elicitation_id"]),
            schema: value["requested_schema"],
            propertyOrder: ClaudeWireRead.list(value["property_order"]) { ClaudeWireRead.short($0) })
    }
}

/// A control request of Octopod's that the CLI refused. `message` is the CLI's own text: it is
/// neither logged nor shown. Only `code` may be logged.
struct ClaudeControlError: Error, Sendable, Equatable {
    let message: String
    /// `bypass_not_launched`, …
    let code: String?
}

// MARK: Initialize

struct ClaudeCommandEntry: Sendable, Equatable {
    let name: String
    let description: String
    let argumentHint: String
    let aliases: [String]
    let builtin: Bool
}

struct ClaudeAgentEntry: Sendable, Equatable {
    let name: String
    let description: String
    let model: String?
}

struct ClaudeModelEntry: Sendable, Equatable {
    /// What `--model` and `set_model` take (`default`, `opus`, …).
    let value: String
    let displayName: String?
    let description: String?
    let effortLevels: [String]
}

/// The reply to `initialize`. The account's email and organisation are not fields: they are
/// dropped here and never stored, logged or sent to a client (spec §4.2, §7.1).
struct ClaudeInitializeReply: Sendable, Equatable {
    let commands: [ClaudeCommandEntry]
    let agents: [ClaudeAgentEntry]
    let models: [ClaudeModelEntry]
    /// `account.subscriptionType` (`Claude Ultra`, …).
    let subscription: String?
    /// `account.apiProvider` (`firstParty`, …).
    let apiProvider: String?
    let version: String?
    let permissionMode: String?
    let capabilities: [String]

    /// The reply's `response` payload, as raw JSON.
    static func decode(_ data: Data) -> ClaudeInitializeReply? {
        (try? JSONDecoder().decode(JSONValue.self, from: data)).flatMap(ClaudeInitializeReply.init)
    }

    init?(_ value: JSONValue) {
        guard case .object = value else { return nil }
        commands = ClaudeWireRead.list(value["commands"], max: ClaudeWireRead.maxCatalog, Self.command)
        agents = ClaudeWireRead.list(value["agents"], max: ClaudeWireRead.maxCatalog) { agent in
            ClaudeWireRead.short(agent["name"]).map { name in
                ClaudeAgentEntry(
                    name: name, description: agent["description"]?.stringValue ?? "",
                    model: ClaudeWireRead.short(agent["model"]))
            }
        }
        models = ClaudeWireRead.list(value["models"], max: ClaudeWireRead.maxCatalog, Self.model)
        subscription = ClaudeWireRead.short(value["account"]?["subscriptionType"])
        apiProvider = ClaudeWireRead.short(value["account"]?["apiProvider"])
        version = ClaudeWireRead.short(value["claude_code_version"])
        permissionMode = ClaudeWireRead.short(value["current_permission_mode"])
        capabilities = ClaudeWireRead.list(value["capabilities"]) { ClaudeWireRead.identifier($0) }
    }

    private static func command(_ value: JSONValue) -> ClaudeCommandEntry? {
        guard let name = ClaudeWireRead.short(value["name"]) else { return nil }
        return ClaudeCommandEntry(
            name: name, description: value["description"]?.stringValue ?? "",
            argumentHint: value["argumentHint"]?.stringValue ?? "",
            aliases: ClaudeWireRead.list(value["aliases"]) { ClaudeWireRead.short($0) },
            builtin: value["builtin"] == .bool(true))
    }

    private static func model(_ value: JSONValue) -> ClaudeModelEntry? {
        guard let name = ClaudeWireRead.short(value["value"]) else { return nil }
        return ClaudeModelEntry(
            value: name, displayName: ClaudeWireRead.short(value["displayName"]),
            description: value["description"]?.stringValue,
            effortLevels: ClaudeWireRead.list(value["supportedEffortLevels"]) { ClaudeWireRead.identifier($0) })
    }
}

// MARK: Privacy

/// Removes who the account belongs to from a reply before anything else sees it (spec §4.2,
/// §7.1). `account` keeps only `subscriptionType` and `apiProvider`, and every member named
/// in `personalKeys` is removed at any depth.
enum ClaudePrivacy {
    static let accountKeys: Set<String> = ["subscriptionType", "apiProvider"]
    static let personalKeys: Set<String> = [
        "email", "emailAddress", "email_address", "organization", "organizationName", "organization_name",
        "organizationUuid", "organization_uuid", "accountUuid", "account_uuid",
    ]

    static func scrubbed(_ value: JSONValue) -> JSONValue {
        switch value {
        case .array(let items):
            return .array(items.map(scrubbed))
        case .object(let members):
            var kept: [String: JSONValue] = [:]
            for (key, member) in members where !personalKeys.contains(key) {
                kept[key] = key == "account" ? account(member) : scrubbed(member)
            }
            return .object(kept)
        default:
            return value
        }
    }

    private static func account(_ value: JSONValue) -> JSONValue {
        guard case .object(let members) = value else { return .null }
        return .object(members.filter { accountKeys.contains($0.key) })
    }
}

// MARK: Readers

/// Tolerant, bounded readers for stream-json values: a value of the wrong type is `nil`.
enum ClaudeWireRead {
    /// Ids (`toolu_…`, uuids, request ids) and names of types.
    static let maxIdentifierBytes = 128
    static let maxTypeBytes = 64
    static let uuidBytes = 36
    /// Short fields: names, models, statuses.
    static let maxShortBytes = 256
    /// Blocks per message, servers, suggestions and other lists.
    static let maxItems = 512
    /// Commands, agents and models in the `initialize` reply.
    static let maxCatalog = 4_096
    /// The name of a type that was not a short identifier.
    static let invalid = "invalid"

    /// 1 to `maxBytes` bytes of `[A-Za-z0-9._:-]`.
    static func identifier(_ value: JSONValue?, maxBytes: Int = maxIdentifierBytes) -> String? {
        guard let text = value?.stringValue, (1...maxBytes).contains(text.utf8.count),
              text.utf8.allSatisfy(isIdentifierByte)
        else { return nil }
        return text
    }

    /// A conversation id: a UUID in its 36-character text form (which is also a safe id).
    static func uuid(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue, text.utf8.count == uuidBytes, UUID(uuidString: text) != nil else {
            return nil
        }
        return text
    }

    /// A non-empty string of at most `maxShortBytes` bytes.
    static func short(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue, (1...maxShortBytes).contains(text.utf8.count) else { return nil }
        return text
    }

    static func number(_ value: JSONValue?) -> Double? {
        guard case .number(let number) = value else { return nil }
        return number
    }

    /// A whole number that fits an `Int`.
    static func integer(_ value: JSONValue?) -> Int? {
        number(value).flatMap { Int(exactly: $0) }
    }

    /// The first `max` elements of an array that `transform` reads; others are skipped.
    static func list<T>(_ value: JSONValue?, max: Int = maxItems, _ transform: (JSONValue) -> T?) -> [T] {
        guard case .array(let items) = value else { return [] }
        return items.prefix(max).compactMap(transform)
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: ":"), UInt8(ascii: "-"):
            true
        default:
            false
        }
    }
}
