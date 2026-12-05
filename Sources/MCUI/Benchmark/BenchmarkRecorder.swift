import Foundation

/// Collects a run's measurements: every frame's gap, the main thread's awake time, this
/// process's CPU, and the diagnostics' counts once a second, each under the phase it
/// happened in. It does no timing of its own: the frame clock, the run-loop meter and the
/// diagnostics' second call in (so tests can drive it by hand).
@MainActor
final class BenchmarkRecorder {
    /// A phase's running totals.
    private struct Totals {
        var gaps: [Double] = []
        var busy = 0.0
        var cpu = 0.0
        var wall = 0.0
        var probe = ProbeCounts()
    }

    private(set) var phase: BenchmarkPhase = .setup
    /// The display's frame budget (seconds), from the last frame.
    private(set) var budget = 1.0 / 60
    private(set) var seconds: [BenchmarkSecond] = []
    private var order: [BenchmarkPhase] = []
    private var totals: [BenchmarkPhase: Totals] = [:]
    /// The current second's gaps and awake time.
    private var secondGaps: [Double] = []
    private var secondBusy = 0.0
    private var lastFrame: TimeInterval?
    /// When the phase and the second began: (wall time, CPU time), in seconds.
    private var phaseStart: (wall: Double, cpu: Double)
    private var secondStart: (wall: Double, cpu: Double)
    private let origin: Double
    private let now: () -> Double
    private let cpu: () -> Double

    /// - Parameters:
    ///   - now: a monotonic clock, in seconds.
    ///   - cpu: this process's CPU time so far, in seconds (`ProcessCPU.seconds`).
    init(now: @escaping () -> Double, cpu: @escaping () -> Double) {
        self.now = now
        self.cpu = cpu
        let start = (wall: now(), cpu: cpu())
        origin = start.wall
        phaseStart = start
        secondStart = start
    }

    /// The next phase begins; the last one's wall and CPU time are closed.
    func enter(_ next: BenchmarkPhase) {
        closePhase()
        phase = next
        lastFrame = nil
    }

    private func closePhase() {
        let wall = now()
        let used = cpu()
        if phase != .setup {
            var phaseTotals = totals[phase] ?? Totals()
            phaseTotals.wall += wall - phaseStart.wall
            phaseTotals.cpu += used - phaseStart.cpu
            totals[phase] = phaseTotals
            if !order.contains(phase) { order.append(phase) }
        }
        phaseStart = (wall, used)
    }

    /// A display-link frame at `timestamp` on a display with `budget` seconds per frame.
    /// The first frame of a phase only starts its clock.
    func noteFrame(at timestamp: TimeInterval, budget: TimeInterval) {
        self.budget = budget
        defer { lastFrame = timestamp }
        guard phase != .setup, let last = lastFrame, timestamp > last else { return }
        let gap = timestamp - last
        totals[phase, default: Totals()].gaps.append(gap)
        secondGaps.append(gap)
    }

    /// The main thread was awake for `seconds`.
    func noteBusy(_ seconds: Double) {
        guard phase != .setup else { return }
        totals[phase, default: Totals()].busy += seconds
        secondBusy += seconds
    }

    /// A second ends: its line, with what the probe counted in it (nil while diagnostics
    /// count nothing).
    func endSecond(probe: ProbeCounts?) {
        let wall = now()
        let used = cpu()
        let elapsed = max(wall - secondStart.wall, 0.001)
        if phase != .setup {
            let counts = probe ?? ProbeCounts()
            totals[phase, default: Totals()].probe = totals[phase, default: Totals()].probe.adding(counts)
            seconds.append(BenchmarkSecond(
                t: FrameStats.rounded(wall - origin), phase: phase, frames: .of(secondGaps, budget: budget),
                mainBusyMs: FrameStats.ms(secondBusy), cpuPercent: FrameStats.rounded((used - secondStart.cpu) * 100 / elapsed),
                probe: counts))
        }
        secondGaps = []
        secondBusy = 0
        secondStart = (wall, used)
    }

    /// The phases measured, in the order they ran (closing the current one).
    func summaries() -> [BenchmarkPhaseSummary] {
        closePhase()
        return order.compactMap { phase in totals[phase].map { summary(phase, $0) } }
    }

    private func summary(_ phase: BenchmarkPhase, _ phaseTotals: Totals) -> BenchmarkPhaseSummary {
        let wall = max(phaseTotals.wall, 0.001)
        return BenchmarkPhaseSummary(
            phase: phase, seconds: FrameStats.rounded(phaseTotals.wall), frames: .of(phaseTotals.gaps, budget: budget),
            mainBusyMsPerSecond: FrameStats.rounded(phaseTotals.busy * 1_000 / wall),
            cpuPercent: FrameStats.rounded(phaseTotals.cpu * 100 / wall), probe: phaseTotals.probe)
    }
}

/// This process's CPU time (user and system, every thread), in seconds.
enum ProcessCPU {
    static func seconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return interval(usage.ru_utime) + interval(usage.ru_stime)
    }

    static func interval(_ value: timeval) -> Double {
        Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000
    }
}

/// A monotonic clock in seconds.
enum MonotonicClock {
    static func seconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }
}
