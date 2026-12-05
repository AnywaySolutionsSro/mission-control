import AppKit
import Foundation
import Testing
@testable import MCUI

/// LOOP1: the laptop benchmark's launch arguments, statistics, recorder, gesture and output.
@MainActor
struct BenchmarkOptionsTests {
    static let app = "/Applications/Octopod.app/Contents/MacOS/Octopod"

    @Test func withoutTheFlagThereIsNoBenchmark() {
        #expect(BenchmarkOptions.parse([Self.app]) == nil)
        #expect(BenchmarkOptions.parse([Self.app, "-NSDocumentRevisionsDebugMode", "YES"]) == nil)
        #expect(BenchmarkOptions.parse([Self.app, "--benchmark-seconds", "9"]) == nil)
        #expect(BenchmarkOptions.parse([BenchmarkOptions.flag]) == nil, "arguments[0] is the program")
    }

    @Test func theDefaultsAndEveryOption() throws {
        let plain = try BenchmarkOptions.parse([Self.app, "--octopod-benchmark", "scroll"])?.get()
        #expect(plain == BenchmarkOptions(scenario: .scroll, sessionId: nil, seconds: 20, screen: .current, tag: nil))
        let full = try BenchmarkOptions.parse([
            Self.app, "-ApplePersistenceIgnoreState", "YES", "--octopod-benchmark", "scroll", "--benchmark-session", "s-1.a_b",
            "--benchmark-seconds", "45", "--benchmark-screen", "external", "--benchmark-tag", "loop-1-builtin",
        ])?.get()
        #expect(full == BenchmarkOptions(scenario: .scroll, sessionId: "s-1.a_b", seconds: 45, screen: .external, tag: "loop-1-builtin"))
        let builtin = try BenchmarkOptions.parse([Self.app, "--octopod-benchmark", "scroll", "--benchmark-screen", "builtin"])?.get()
        #expect(builtin?.screen == .builtin)
    }

    @Test(arguments: [
        (["--octopod-benchmark"], BenchmarkOptionsError.invalid("--octopod-benchmark")),
        (["--octopod-benchmark", "typing"], .invalid("--octopod-benchmark")),
        (["--octopod-benchmark", "scroll", "--benchmark-seconds", "4"], .invalid("--benchmark-seconds")),
        (["--octopod-benchmark", "scroll", "--benchmark-seconds", "301"], .invalid("--benchmark-seconds")),
        (["--octopod-benchmark", "scroll", "--benchmark-seconds", "ten"], .invalid("--benchmark-seconds")),
        (["--octopod-benchmark", "scroll", "--benchmark-screen", "left"], .invalid("--benchmark-screen")),
        (["--octopod-benchmark", "scroll", "--benchmark-session", "../x"], .invalid("--benchmark-session")),
        (["--octopod-benchmark", "scroll", "--benchmark-session"], .invalid("--benchmark-session")),
        (["--octopod-benchmark", "scroll", "--benchmark-tag", "a/b"], .invalid("--benchmark-tag")),
        (["--octopod-benchmark", "scroll", "--benchmark-speed", "2"], .unknown("--benchmark-speed")),
    ])
    func badArgumentsAreNamed(arguments: [String], error: BenchmarkOptionsError) {
        #expect(BenchmarkOptions.parse([Self.app] + arguments) == .failure(error))
        #expect(error.message.hasPrefix(arguments.last == "2" ? "--benchmark-speed is not" : "--"))
    }

    @Test func namesArePlain() {
        #expect(BenchmarkOptions.isPlainName("loop-20261205-builtin"))
        #expect(BenchmarkOptions.isPlainName("A.b_9"))
        for bad in ["", "-x", ".x", "a b", "a/b", "ä", String(repeating: "a", count: 65)] {
            #expect(!BenchmarkOptions.isPlainName(bad), "\(bad)")
        }
        #expect(BenchmarkOptionsError.invalid("--x").message == "--x has a missing or invalid value")
        #expect(BenchmarkOptionsError.unknown("--x").message == "--x is not a benchmark option")
    }
}

@MainActor
struct BenchmarkStatsTests {
    @Test func frameStatsArePercentilesOfTheGaps() {
        let budget = 1.0 / 120
        let gaps = Array(repeating: budget, count: 90) + Array(repeating: 2 * budget, count: 9) + [0.1]
        let stats = FrameStats.of(gaps, budget: budget)
        #expect(stats.frames == 100)
        #expect(stats.p50Ms == 8.33)
        #expect(stats.p95Ms == 16.67)
        #expect(stats.p99Ms == 16.67)
        #expect(stats.longestMs == 100)
        #expect(stats.overBudget == 10)
        #expect(stats.overBudgetPercent == 10)
        #expect(FrameStats.of([], budget: budget) == FrameStats(
            frames: 0, p50Ms: 0, p95Ms: 0, p99Ms: 0, longestMs: 0, overBudget: 0, overBudgetPercent: 0))
        #expect(FrameStats.percentile([3], 0) == 3)
    }

    @Test func probeCountsSumAndComeFromTheProbe() {
        let probe = RenderProbe()
        probe.note(.timelineRow)
        probe.noteWrite(.hover)
        probe.noteScroll()
        probe.noteTimelineUpdate()
        probe.noteRootLayout(took: .milliseconds(2))
        probe.noteRootSizing(isMinimum: true, took: .milliseconds(1))
        probe.messages.noteSent("watchTimeline", at: .now)
        probe.messages.noteApplied("timeline", items: 1, at: .now)
        let counts = ProbeCounts(probe)
        #expect(counts.layouts == 1 && counts.layoutTimeMs == 2 && counts.minSizes == 1 && counts.minSizeTimeMs == 1)
        #expect(counts.scrolls == 1 && counts.timelineApplies == 1)
        #expect(counts.writes == ["hover": 1] && counts.bodies == ["timelineRow": 1])
        #expect(counts.sent == ["watchTimeline": 1] && counts.received == ["timeline": 1])
        let twice = counts.adding(counts)
        #expect(twice.layouts == 2 && twice.layoutTimeMs == 4 && twice.minSizes == 2 && twice.minSizeTimeMs == 2)
        #expect(twice.scrolls == 2 && twice.timelineApplies == 2 && twice.writes == ["hover": 2] && twice.bodies == ["timelineRow": 2])
        #expect(twice.sent == ["watchTimeline": 2] && twice.received == ["timeline": 2])
    }

    @Test func theResultIsSortedJSON() throws {
        var result = BenchmarkResult()
        result.error = "stopped"
        let text = String(decoding: try result.encoded(), as: UTF8.self)
        #expect(text.contains("\"error\" : \"stopped\""))
        #expect(text.range(of: "\"environment\"")!.lowerBound < text.range(of: "\"error\"")!.lowerBound)
        #expect(try JSONDecoder().decode(BenchmarkResult.self, from: try result.encoded()) == result)
        #expect(BenchmarkResult.formatVersion == 1)
    }
}

@MainActor
struct BenchmarkRecorderTests {
    final class Clock {
        var wall = 100.0
        var cpu = 10.0
    }

    @Test func framesBusyTimeAndCPUAreKeptByPhaseAndBySecond() {
        let clock = Clock()
        let recorder = BenchmarkRecorder(now: { clock.wall }, cpu: { clock.cpu })
        let budget = 1.0 / 120
        recorder.noteFrame(at: 1, budget: budget)
        recorder.noteFrame(at: 2, budget: budget)
        recorder.noteBusy(5)
        recorder.endSecond(probe: nil)
        #expect(recorder.seconds.isEmpty, "setup is not measured")

        recorder.enter(.scroll)
        recorder.noteFrame(at: 10, budget: budget)
        recorder.noteFrame(at: 10 + budget, budget: budget)
        recorder.noteFrame(at: 10 + 3 * budget, budget: budget)
        recorder.noteFrame(at: 10 + 3 * budget, budget: budget)
        recorder.noteBusy(0.25)
        clock.wall += 1
        clock.cpu += 0.2
        var probe = ProbeCounts()
        probe.layouts = 3
        recorder.endSecond(probe: probe)
        recorder.endSecond(probe: nil)
        #expect(recorder.seconds.count == 2)
        let first = recorder.seconds[0]
        #expect(first.phase == .scroll && first.t == 1 && first.frames.frames == 2 && first.frames.overBudget == 1)
        #expect(first.mainBusyMs == 250 && first.cpuPercent == 20 && first.probe.layouts == 3)

        clock.wall += 1
        clock.cpu += 0.1
        recorder.enter(.resize)
        recorder.noteFrame(at: 20, budget: budget)
        recorder.noteFrame(at: 20 + budget, budget: budget)
        clock.wall += 2
        clock.cpu += 0.1
        let phases = recorder.summaries()
        #expect(phases.map(\.phase) == [.scroll, .resize])
        #expect(phases[0].seconds == 2 && phases[0].cpuPercent == 15 && phases[0].mainBusyMsPerSecond == 125)
        #expect(phases[0].frames.frames == 2 && phases[0].probe.layouts == 3)
        #expect(phases[1].seconds == 2 && phases[1].frames.frames == 1 && phases[1].cpuPercent == 5)
        #expect(recorder.budget == budget)
    }

    @Test func aPhaseRunTwiceAddsUp() {
        let clock = Clock()
        let recorder = BenchmarkRecorder(now: { clock.wall }, cpu: { clock.cpu })
        recorder.enter(.idle)
        recorder.noteBusy(0.5)
        clock.wall += 1
        recorder.enter(.scroll)
        clock.wall += 1
        recorder.enter(.idle)
        clock.wall += 1
        let phases = recorder.summaries()
        #expect(phases.map(\.phase) == [.idle, .scroll])
        #expect(phases[0].seconds == 2 && phases[0].mainBusyMsPerSecond == 250, "busy noted before any frame counts")
    }

    @Test func theProcessClocksMove() {
        #expect(ProcessCPU.seconds() > 0)
        #expect(ProcessCPU.interval(timeval(tv_sec: 2, tv_usec: 500_000)) == 2.5)
        let start = MonotonicClock.seconds()
        #expect(MonotonicClock.seconds() >= start)
    }
}

@MainActor
@Suite(.testWindows, .serialized)
struct BenchmarkMeterTests {
    @Test func theBusyMeterAddsEachStretchAwake() {
        var now = 0.0
        var stretches: [Double] = []
        let meter = MainThreadBusyMeter(now: { now }) { stretches.append($0) }
        meter.start()
        #expect(meter.isRunning)
        now = 1
        meter.note(.beforeWaiting)
        meter.note(.beforeWaiting)
        now = 2
        meter.note(.afterWaiting)
        now = 2.5
        meter.note(.beforeWaiting)
        #expect(stretches == [1, 0.5])
        meter.stop()
        meter.stop()
        #expect(!meter.isRunning)
    }

    @Test(.timeLimit(.minutes(15))) func theBusyMeterHearsTheRunLoop() async {
        var total = 0.0
        let meter = MainThreadBusyMeter { total += $0 }
        meter.start()
        #expect(await eventually { total > 0 })
        meter.stop()
    }

    @Test func theFrameClockFollowsTheWindowsScreen() throws {
        var frames: [(TimeInterval, TimeInterval)] = []
        let clock = BenchmarkFrameClock { frames.append(($0, $1)) }
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.close() }
        clock.start(on: window)
        #expect(clock.isRunning)
        let link = try #require(clock.link)
        clock.frame(link)
        clock.note(timestamp: 3)
        #expect(frames.count == 2)
        #expect(frames.last?.0 == 3 && (frames.last?.1 ?? 0) > 0)
        clock.stop()
        #expect(!clock.isRunning)
        let unattached = BenchmarkFrameClock { frames.append(($0, $1)) }
        unattached.note(timestamp: 4)
        #expect(frames.last?.1 == 1.0 / Double(FrameMeterView.fallbackRate), "no window: the fallback rate")
        window.contentView = nil
        clock.start(on: window)
        #expect(!clock.isRunning, "no content view, no link")
    }
}

struct ScrollGestureTests {
    @Test func aGestureDragsCoastsPausesAndTurns() {
        var gesture = ScrollGesture(speed: 1_000, drag: 0.03, coast: 0.025, pause: 0.02, decay: 0.5)
        let dt = 0.01
        var steps: [Double?] = []
        for _ in 0..<12 { steps.append(gesture.next(dt: dt)) }
        #expect(Array(steps[0...2]) == [10, 10, 10], "up at a steady speed")
        #expect(gesture.direction == -1 && gesture.stage == .coast)
        let coasting = steps[3...5].compactMap { $0 }
        #expect(coasting.count == 3 && coasting.allSatisfy { $0 > 0 && $0 < 10 } && coasting[0] > coasting[2], "coasting slows")
        #expect(steps[6] == nil && steps[7] == nil, "a pause")
        #expect(Array(steps[8...10]) == [-10, -10, -10], "then down")
        #expect(ScrollGesture().speed > 0)
    }
}
