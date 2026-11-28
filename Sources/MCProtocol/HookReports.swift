import Foundation

/// What `mc-hook` relays for a lifecycle hook (everything but permission requests,
/// notifications and stops): only these fields, each validated, never the whole input.
/// The keys are Claude Code's own, so the same parser reads Claude's input and the relay.
public struct LifecycleReport: Sendable, Hashable {
    public let toolName: String?
    /// Raw, only bounded: the host checks it is a transcript under its own home.
    public let transcriptPath: String?
    /// `SessionStart`'s `source` (startup, resume, clear, compact, fork).
    public let source: String?
    /// `SessionEnd`'s `reason` (clear, resume, logout, prompt_input_exit, other).
    public let reason: String?

    public init(toolName: String? = nil, transcriptPath: String? = nil, source: String? = nil, reason: String? = nil) {
        self.toolName = toolName
        self.transcriptPath = transcriptPath
        self.source = source
        self.reason = reason
    }

    /// Reads and validates the fields; anything invalid or missing is `nil`.
    public init(payload: JSONValue) {
        toolName = HookFields.toolName(payload["tool_name"])
        transcriptPath = HookFields.boundedPath(payload["transcript_path"])
        source = HookFields.token(payload["source"])
        reason = HookFields.token(payload["reason"])
    }

    public var payload: JSONValue {
        var members: [String: JSONValue] = [:]
        members["tool_name"] = toolName.map(JSONValue.string)
        members["transcript_path"] = transcriptPath.map(JSONValue.string)
        members["source"] = source.map(JSONValue.string)
        members["reason"] = reason.map(JSONValue.string)
        return .object(members)
    }
}

/// What `mc-hook statusline` relays from Claude Code's status line input: the model, the
/// context window used, the session's cost estimate and the subscription limits.
public struct StatusReport: Sendable, Hashable {
    public let model: String?
    public let contextUsedPercent: Double?
    public let costUSD: Double?
    public let fiveHourPercent: Double?
    /// Epoch seconds.
    public let fiveHourResetsAt: Double?
    public let sevenDayPercent: Double?
    /// Epoch seconds.
    public let sevenDayResetsAt: Double?

    public init(
        model: String? = nil, contextUsedPercent: Double? = nil, costUSD: Double? = nil,
        fiveHourPercent: Double? = nil, fiveHourResetsAt: Double? = nil,
        sevenDayPercent: Double? = nil, sevenDayResetsAt: Double? = nil
    ) {
        self.model = model
        self.contextUsedPercent = contextUsedPercent
        self.costUSD = costUSD
        self.fiveHourPercent = fiveHourPercent
        self.fiveHourResetsAt = fiveHourResetsAt
        self.sevenDayPercent = sevenDayPercent
        self.sevenDayResetsAt = sevenDayResetsAt
    }

    private enum Key {
        static let model = "model"
        static let context = "context_used_percent"
        static let cost = "cost_usd"
        static let fiveHour = "five_hour_percent"
        static let fiveHourResets = "five_hour_resets_at"
        static let sevenDay = "seven_day_percent"
        static let sevenDayResets = "seven_day_resets_at"
    }

    /// Reads the relayed payload, validating every field again.
    public init(payload: JSONValue) {
        model = HookFields.modelName(payload[Key.model])
        contextUsedPercent = HookFields.percent(payload[Key.context])
        costUSD = HookFields.cost(payload[Key.cost])
        fiveHourPercent = HookFields.percent(payload[Key.fiveHour])
        fiveHourResetsAt = HookFields.epochSeconds(payload[Key.fiveHourResets])
        sevenDayPercent = HookFields.percent(payload[Key.sevenDay])
        sevenDayResetsAt = HookFields.epochSeconds(payload[Key.sevenDayResets])
    }

    public var payload: JSONValue {
        var members: [String: JSONValue] = [:]
        members[Key.model] = model.map(JSONValue.string)
        members[Key.context] = contextUsedPercent.map(JSONValue.number)
        members[Key.cost] = costUSD.map(JSONValue.number)
        members[Key.fiveHour] = fiveHourPercent.map(JSONValue.number)
        members[Key.fiveHourResets] = fiveHourResetsAt.map(JSONValue.number)
        members[Key.sevenDay] = sevenDayPercent.map(JSONValue.number)
        members[Key.sevenDayResets] = sevenDayResetsAt.map(JSONValue.number)
        return .object(members)
    }
}
