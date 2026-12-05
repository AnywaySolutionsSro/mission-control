import Foundation

/// One agent's subscription windows as the host last heard them (`ServerMessage.agentUsage`):
/// from a live session of the agent, or from the host's own short read-only probe (Codex,
/// while none of its sessions runs). Only to a client that announced `ClientFeature.agentUsage`.
public struct AgentUsage: Codable, Sendable, Hashable {
    /// More windows than any agent reports are dropped: Claude's five-hour and weekly
    /// windows and a few per-model weekly ones.
    public static let maxWindows = 8
    /// More reports than there are agents are dropped (`bounded`).
    public static let maxAgents = 8

    public let agent: AgentKind
    /// Shortest first, every-model windows before per-model ones of the same length, one per
    /// length and model (a window of unknown length last), at most `maxWindows`.
    public let windows: [UsageWindow]
    /// A window is used up: the agent refuses turns until it resets.
    public let limitReached: Bool
    /// Claude only: a window is used up and the account goes on on extra (paid) usage
    /// (`isUsingOverage`).
    public let usingExtraUsage: Bool
    /// When the host last heard these windows.
    public let observedAt: Date

    public init(agent: AgentKind, windows: [UsageWindow], limitReached: Bool, usingExtraUsage: Bool = false, observedAt: Date) {
        self.agent = agent
        self.windows = Self.ordered(windows)
        self.limitReached = limitReached
        self.usingExtraUsage = usingExtraUsage
        self.observedAt = observedAt
    }

    /// The window `minutes` long that counts `model` (nil: every model), if one was reported.
    public func window(minutes: Int, model: String? = nil) -> UsageWindow? {
        windows.first { $0.windowMinutes == minutes && $0.model == model }
    }

    /// The reports a client keeps: one per known agent (the first), at most `maxAgents`.
    public static func bounded(_ reports: [AgentUsage]) -> [AgentUsage] {
        var seen = Set<AgentKind>()
        var kept: [AgentUsage] = []
        for report in reports where report.agent != .unknown && kept.count < maxAgents {
            guard seen.insert(report.agent).inserted else { continue }
            kept.append(report)
        }
        return kept
    }

    /// Shortest first, every-model before per-model, the first of each length and model, at
    /// most `maxWindows`.
    public static func ordered(_ windows: [UsageWindow]) -> [UsageWindow] {
        var seen = Set<Key>()
        let unique = windows.prefix(maxWindows * 4).filter { seen.insert(Key($0)).inserted }
        let sorted = unique.enumerated().sorted { a, b in
            let (left, right) = (Key(a.element), Key(b.element))
            if left.minutes != right.minutes { return left.minutes < right.minutes }
            if (left.model == nil) != (right.model == nil) { return left.model == nil }
            return a.offset < b.offset
        }
        return Array(sorted.map(\.element).prefix(maxWindows))
    }

    /// What makes two windows the same window: their length (unknown last) and their model.
    private struct Key: Hashable {
        let minutes: Int
        let model: String?

        init(_ window: UsageWindow) {
            minutes = window.windowMinutes ?? .max
            model = window.model
        }
    }

    private enum CodingKeys: String, CodingKey {
        case agent, windows, limitReached, usingExtraUsage, observedAt
    }

    /// A window that does not decode is left out; the rest of the report stands.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let windows = try container.decodeIfPresent([Lossy].self, forKey: .windows) ?? []
        self.init(
            agent: try container.decode(AgentKind.self, forKey: .agent),
            windows: windows.compactMap(\.window),
            limitReached: try container.decodeIfPresent(Bool.self, forKey: .limitReached) ?? false,
            usingExtraUsage: (try? container.decodeIfPresent(Bool.self, forKey: .usingExtraUsage)) == true,
            observedAt: try container.decode(Date.self, forKey: .observedAt))
    }

    private struct Lossy: Decodable {
        let window: UsageWindow?

        init(from decoder: any Decoder) throws {
            window = try? UsageWindow(from: decoder)
        }
    }
}
