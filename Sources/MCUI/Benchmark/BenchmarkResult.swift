import Foundation

/// What a run measures in turn (`BenchmarkRun`).
public enum BenchmarkPhase: String, Codable, Sendable, CaseIterable {
    /// Before measuring: waiting for the link, choosing the session.
    case setup
    /// The open conversation, untouched.
    case idle
    /// Trackpad-like scrolling up and down.
    case scroll
    /// The sessions list hidden and shown.
    case sessionList
    /// The sidebar pinned and unpinned.
    case sidebar
    /// The window narrowed and widened in steps.
    case resize
}

/// Frame times over a stretch of frames: the gaps between display-link frames, in ms.
public struct FrameStats: Codable, Equatable, Sendable {
    public var frames: Int
    public var p50Ms: Double
    public var p95Ms: Double
    public var p99Ms: Double
    public var longestMs: Double
    /// Gaps of more than one and a half frame budgets: at least one frame was missed.
    public var overBudget: Int
    public var overBudgetPercent: Double

    /// The stats of `gaps` (seconds) against `budget` (seconds per frame).
    static func of(_ gaps: [Double], budget: Double) -> FrameStats {
        let sorted = gaps.sorted()
        let over = gaps.filter { $0 > budget * 1.5 }.count
        return FrameStats(
            frames: gaps.count, p50Ms: ms(percentile(sorted, 0.50)), p95Ms: ms(percentile(sorted, 0.95)),
            p99Ms: ms(percentile(sorted, 0.99)), longestMs: ms(sorted.last ?? 0), overBudget: over,
            overBudgetPercent: rounded(gaps.isEmpty ? 0 : Double(over) * 100 / Double(gaps.count)))
    }

    /// Nearest rank on sorted values; 0 for none.
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((fraction * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    static func ms(_ seconds: Double) -> Double {
        rounded(seconds * 1_000)
    }

    /// Two decimals: what a reader compares.
    static func rounded(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }
}

/// What the diagnostics' probe counted (`RenderProbe`), summed over a stretch.
public struct ProbeCounts: Codable, Equatable, Sendable {
    public var layouts = 0
    public var layoutTimeMs = 0.0
    public var minSizes = 0
    public var minSizeTimeMs = 0.0
    public var scrolls = 0
    public var timelineApplies = 0
    public var writes: [String: Int] = [:]
    public var bodies: [String: Int] = [:]
    public var sent: [String: Int] = [:]
    public var received: [String: Int] = [:]

    public init() {}

    @MainActor init(_ probe: RenderProbe) {
        layouts = probe.rootLayouts
        layoutTimeMs = FrameStats.ms(probe.rootLayoutTime.timeInterval)
        minSizes = probe.minimumSizings
        minSizeTimeMs = FrameStats.ms(probe.minimumSizingTime.timeInterval)
        scrolls = probe.scrollEvents
        timelineApplies = probe.timelineUpdates
        writes = Dictionary(uniqueKeysWithValues: probe.writes.map { ($0.key.rawValue, $0.value) })
        bodies = Dictionary(uniqueKeysWithValues: probe.counts.map { ($0.key.rawValue, $0.value) })
        sent = probe.messages.sent
        received = probe.messages.received
    }

    /// The sum of two stretches.
    func adding(_ other: ProbeCounts) -> ProbeCounts {
        var sum = self
        sum.layouts += other.layouts
        sum.layoutTimeMs = FrameStats.rounded(layoutTimeMs + other.layoutTimeMs)
        sum.minSizes += other.minSizes
        sum.minSizeTimeMs = FrameStats.rounded(minSizeTimeMs + other.minSizeTimeMs)
        sum.scrolls += other.scrolls
        sum.timelineApplies += other.timelineApplies
        sum.writes = sum.writes.merging(other.writes, uniquingKeysWith: +)
        sum.bodies = sum.bodies.merging(other.bodies, uniquingKeysWith: +)
        sum.sent = sum.sent.merging(other.sent, uniquingKeysWith: +)
        sum.received = sum.received.merging(other.received, uniquingKeysWith: +)
        return sum
    }
}

/// One second of the run.
public struct BenchmarkSecond: Codable, Equatable, Sendable {
    /// Seconds since measuring began, at the end of this second.
    public var t: Double
    public var phase: BenchmarkPhase
    public var frames: FrameStats
    /// Time the main thread was awake (not waiting in its run loop), in ms.
    public var mainBusyMs: Double
    /// This process's CPU over the second, in % of one core.
    public var cpuPercent: Double
    public var probe: ProbeCounts
}

/// One phase of the run.
public struct BenchmarkPhaseSummary: Codable, Equatable, Sendable {
    public var phase: BenchmarkPhase
    public var seconds: Double
    public var frames: FrameStats
    /// Main-thread awake time per second, in ms.
    public var mainBusyMsPerSecond: Double
    public var cpuPercent: Double
    public var probe: ProbeCounts
}

/// Where the run happened.
public struct BenchmarkEnvironment: Codable, Equatable, Sendable {
    public var screenName = ""
    public var builtInScreen = false
    public var scale = 0.0
    public var refreshHz = 0
    public var budgetMs = 0.0
    public var windowWidth = 0.0
    public var windowHeight = 0.0
    /// `remote` (a laptop on the Studio's link) or `local`.
    public var link = ""
    /// The pointer rested over the conversation while it scrolled (hover changes as rows
    /// pass under it, as with a real trackpad).
    public var pointerOverConversation = false
    public var appVersion = ""
    public var system = ""

    public init() {}
}

/// The scroll phase's own numbers: which session, and how far it really moved.
public struct BenchmarkScroll: Codable, Equatable, Sendable {
    public var sessionId = ""
    public var rows = 0
    public var events = 0
    /// The total distance the conversation's clip view moved, in points.
    public var distancePt = 0.0
    public var documentHeightPt = 0.0
    /// The conversations looked at when choosing, in turn.
    public var candidates: [BenchmarkCandidate] = []

    public init() {}
}

/// A conversation looked at when choosing, with its rows held (nil: it did not load).
public struct BenchmarkCandidate: Codable, Equatable, Sendable {
    public var sessionId: String
    public var rows: Int?
}

/// The whole result: `~/octopod-loop/result-<tag>.json`.
public struct BenchmarkResult: Codable, Equatable, Sendable {
    public static let formatVersion = 1
    public var formatVersion = BenchmarkResult.formatVersion
    public var startedAt = ""
    public var scenario = BenchmarkOptions.Scenario.scroll.rawValue
    public var requestedSeconds = 0
    public var requestedScreen = BenchmarkOptions.Screen.current.rawValue
    public var environment = BenchmarkEnvironment()
    public var scroll = BenchmarkScroll()
    /// The scroll phase's frames and CPU: what the targets are checked against.
    public var summary: BenchmarkPhaseSummary?
    /// Frames over budget, by phase.
    public var longFramesByPhase: [String: Int] = [:]
    public var phases: [BenchmarkPhaseSummary] = []
    public var perSecond: [BenchmarkSecond] = []
    /// Why the run stopped early; nil when it measured everything.
    public var error: String?

    public init() {}

    /// Sorted keys and indentation, so two results diff line by line.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
