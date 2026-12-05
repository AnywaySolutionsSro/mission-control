import Foundation

/// When automatic housekeeping runs. Pure: it is told the time and the Studio's state and
/// answers "wait until" or "run"; it holds no timer and reads nothing itself.
///
/// - The first run is due `startDelay` after the host started, then every `interval`.
/// - A session ending makes a run due `afterSession` later (never later than it already was).
/// - A due run waits for a quiet moment (no session working, load per core under
///   `quietLoadPerCore`, thermal state calm), asking again every `recheck`; after
///   `longestWait` it runs anyway, in the background.
/// - Free space under the threshold runs at once, busy or not, at most once per
///   `lowDiskPause`.
/// - One run at a time: after `.run` nothing else starts until `finished(at:)`.
struct HousekeepingSchedule: Equatable, Sendable {
    struct Settings: Equatable, Sendable {
        /// Between regular runs; kept within `intervalRange`. The others are kept sane too:
        /// `recheck` and `longestWait` are at least `shortestRecheck`, and a delay that is negative, not a
        /// number or over `longestDelay` is replaced by its standard value.
        var interval: TimeInterval = 6 * 3600
        var startDelay: TimeInterval = 600
        var afterSession: TimeInterval = 300
        var recheck: TimeInterval = 300
        var longestWait: TimeInterval = 12 * 3600
    }

    /// What the Studio looks like right now, as the caller measured it.
    struct Conditions: Equatable, Sendable {
        var anySessionWorking: Bool
        /// The 1-minute load average divided by the number of cores.
        var loadPerCore: Double
        /// Thermal state nominal or fair.
        var thermalIsCalm: Bool
        /// Of the home folder's volume; nil when the system would not say.
        var freeBytes: Int64?
        var totalBytes: Int64?
    }

    enum Decision: Equatable, Sendable { case wait(until: Date), run(Mode) }

    enum Mode: Equatable, Sendable {
        /// Due, at a quiet moment.
        case normal
        /// Due for `longestWait` without a quiet moment: runs anyway, at background priority.
        case background
        /// Free space is under the threshold: runs at once.
        case lowDisk
    }

    static let intervalRange: ClosedRange<TimeInterval> = 3600...(24 * 3600)
    /// A run waits while the load per core is this or more.
    static let quietLoadPerCore = 0.7
    /// A low-disk run does not follow another run sooner than this.
    static let lowDiskPause: TimeInterval = 3600
    /// A busy Studio is not asked again sooner than this, whatever the settings say.
    static let shortestRecheck: TimeInterval = 60
    static let longestDelay: TimeInterval = 7 * 86_400
    static let lowDiskFloorBytes: Int64 = 10_000_000_000
    /// Low disk is under one part in this many of the volume (5%), when that is more than the floor.
    static let lowDiskDivisor: Int64 = 20

    /// A delay as given when it is a time from now to a week ahead, else the standard one.
    private static func sane(_ delay: TimeInterval, or standard: TimeInterval) -> TimeInterval {
        (0...longestDelay).contains(delay) ? delay : standard
    }

    private var settings: Settings
    private var dueAt: Date
    /// When a session that ended made a run due (before it starts); nil when none did.
    private var sessionDueAt: Date?
    private var isRunning = false
    private var lastFinishedAt: Date?
    /// A session ended during the run: when the next run is due for it.
    private var queuedAt: Date?

    init(startedAt: Date, settings: Settings = Settings()) {
        let standard = Settings()
        var kept = settings
        // (A value that is not a number fails the comparison and reads as the shortest.)
        kept.interval = settings.interval >= Self.intervalRange.lowerBound
            ? min(settings.interval, Self.intervalRange.upperBound) : Self.intervalRange.lowerBound
        kept.recheck = settings.recheck >= Self.shortestRecheck ? min(settings.recheck, Self.intervalRange.upperBound) : Self.shortestRecheck
        kept.startDelay = Self.sane(settings.startDelay, or: standard.startDelay)
        kept.afterSession = Self.sane(settings.afterSession, or: standard.afterSession)
        kept.longestWait = max(Self.sane(settings.longestWait, or: standard.longestWait), Self.shortestRecheck)
        self.settings = kept
        dueAt = startedAt.addingTimeInterval(kept.startDelay)
    }

    /// The engine's session count changed between two ticks: a smaller count makes a run due
    /// in five minutes; a larger or equal one changes nothing.
    mutating func sessionsChanged(from old: Int, to new: Int, at now: Date) {
        guard new < old else { return }
        let wanted = now.addingTimeInterval(settings.afterSession)
        if isRunning {
            queuedAt = min(queuedAt ?? wanted, wanted)
        } else {
            dueAt = min(dueAt, wanted)
            sessionDueAt = min(sessionDueAt ?? wanted, wanted)
        }
    }

    /// The user changed the interval (kept within `intervalRange`): the next regular run is
    /// one new interval from `now`, or sooner when it was already due sooner for the first
    /// run or for a session that ended. A run in progress, a run queued for after it and the
    /// low-disk pause are kept; a run in progress ends with the new interval.
    mutating func changeInterval(to interval: TimeInterval, at now: Date) {
        settings.interval = interval >= Self.intervalRange.lowerBound ? min(interval, Self.intervalRange.upperBound) : Self.intervalRange.lowerBound
        guard !isRunning else { return }
        let regular = now.addingTimeInterval(settings.interval)
        let earlier = lastFinishedAt == nil ? dueAt : sessionDueAt
        dueAt = min(regular, earlier ?? regular)
    }

    /// What to do now. `.run` marks a run as started: call `finished(at:)` when it ends.
    mutating func decide(at now: Date, _ conditions: Conditions, lowDiskBytes: Int64) -> Decision {
        guard !isRunning else { return .wait(until: now.addingTimeInterval(settings.recheck)) }
        var lowDiskAt: Date?
        if let free = conditions.freeBytes, free < lowDiskBytes {
            let allowedAt = lastFinishedAt?.addingTimeInterval(Self.lowDiskPause) ?? now
            guard now < allowedAt else { return started(.lowDisk) }
            lowDiskAt = allowedAt
        }
        let regular = regular(at: now, conditions)
        guard case .wait(let until) = regular, let lowDiskAt else { return regular }
        return .wait(until: min(until, lowDiskAt))
    }

    /// The regular schedule, low disk aside.
    private mutating func regular(at now: Date, _ conditions: Conditions) -> Decision {
        guard now >= dueAt else { return .wait(until: dueAt) }
        // (A load that is not a number is not "under" anything: it reads as busy.)
        let isQuiet = !conditions.anySessionWorking && conditions.loadPerCore < Self.quietLoadPerCore && conditions.thermalIsCalm
        if isQuiet { return started(.normal) }
        if now >= dueAt.addingTimeInterval(settings.longestWait) { return started(.background) }
        return .wait(until: now.addingTimeInterval(settings.recheck))
    }

    private mutating func started(_ mode: Mode) -> Decision {
        isRunning = true
        sessionDueAt = nil
        return .run(mode)
    }

    /// The run ended (whatever it did): the next regular one is an interval away, or five
    /// minutes after a session that ended meanwhile.
    mutating func finished(at now: Date) {
        isRunning = false
        lastFinishedAt = now
        let next = now.addingTimeInterval(settings.interval)
        dueAt = min(next, queuedAt ?? next)
        sessionDueAt = queuedAt
        queuedAt = nil
    }

    /// Free space under this is low disk: the larger of 10 GB and 5% of the volume.
    static func lowDiskThreshold(totalBytes: Int64?) -> Int64 {
        max(lowDiskFloorBytes, (totalBytes ?? 0) / lowDiskDivisor)
    }
}
