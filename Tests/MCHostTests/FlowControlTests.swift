import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct FlowWindowTests {
    private let start = ContinuousClock.now

    @Test func startsAtTheMinimumWhichCoversSeveralAcknowledgements() {
        let window = FlowWindow(acknowledged: 0, at: start)
        #expect(window.bytes == FlowWindow.minimumBytes)
        #expect(FlowWindow.minimumBytes == 2 * LinkAck.ackEveryBytes)
    }

    @Test func followsTheDeliveryRateBetweenItsLimits() {
        var window = FlowWindow(acknowledged: 0, at: start)
        // Too soon after the mark to be a sample.
        window.acknowledged(1_000_000, at: start + .milliseconds(100))
        #expect(window.bytes == FlowWindow.minimumBytes)
        // 3 MB in 500 ms is 6 MB/s: a fifth of a second of it, capped at the maximum.
        window.acknowledged(3_000_000, at: start + .milliseconds(500))
        #expect(window.bytes == FlowWindow.maximumBytes)
        // 1 MB/s for a second: the best of the last samples still rules.
        window.acknowledged(4_000_000, at: start + .milliseconds(1_500))
        #expect(window.bytes == FlowWindow.maximumBytes)
    }

    @Test func aSlowLinkKeepsTheMinimumAndAFastSampleAgesOut() {
        var window = FlowWindow(acknowledged: 0, at: start)
        window.acknowledged(400_000, at: start + .seconds(1))
        #expect(window.bytes == 80_000)
        var total: Int64 = 400_000
        for second in 2...(1 + FlowWindow.samplesKept) {
            total += 100_000
            window.acknowledged(total, at: start + .seconds(second))
        }
        // 100 KB/s: a fifth of a second of it.
        #expect(window.bytes == 20_000)
        for second in 10...15 { window.acknowledged(total + Int64(second) * 10_000, at: start + .seconds(second)) }
        // 10 KB/s: under the minimum.
        #expect(window.bytes == FlowWindow.minimumBytes)
    }
}

@Suite struct OutboundSchedulerTests {
    private let start = ContinuousClock.now
    typealias Lane = OutboundScheduler.Lane

    private func line(_ id: Int, bytes: Int = 100) -> Data {
        DegradedLink.line(id, bytes: bytes)
    }

    @Test func theLanesGoInOrderAfterThePongs() {
        var scheduler = OutboundScheduler()
        for id in 1...20 { scheduler.enqueue(line(id, bytes: 700_000), in: .bulk) }
        scheduler.enqueue(line(30), in: .normal)
        scheduler.enqueue(line(31), in: .push)
        scheduler.enqueue(line(32), in: .interactive)
        scheduler.enqueue(line(40), in: .urgent)
        scheduler.enqueuePong(line(50))
        #expect(!scheduler.isEmpty)
        var order: [Data] = []
        for _ in 1...6 { order.append(scheduler.next()!) }
        #expect(order == [line(50), line(40), line(32), line(31), line(30), line(1, bytes: 700_000)])
        #expect(scheduler.written == Int64(500 + 700_000))
    }

    @Test func eachLaneKeepsItsOrderAndItsBound() {
        var scheduler = OutboundScheduler()
        #expect(scheduler.isEmpty)
        let nothing = scheduler.next()
        #expect(nothing == nil)
        #expect(Lane.allCases.map(\.capacity) == [1_024, 64, 256, 32, 32])
        for lane in Lane.allCases {
            for id in 1...lane.capacity {
                #expect(scheduler.hasRoom(in: lane))
                scheduler.enqueue(line(lane.rawValue * 10_000 + id), in: lane)
            }
            #expect(!scheduler.hasRoom(in: lane))
        }
        let first = (1...3).map { _ in scheduler.next() }
        #expect(first == [line(1), line(2), line(3)])
        #expect(scheduler.hasRoom(in: .urgent))
    }

    @Test func onlyTheNewestPongsAreKept() {
        var scheduler = OutboundScheduler()
        for id in 1...(OutboundScheduler.pongCapacity + 2) { scheduler.enqueuePong(line(id)) }
        let first = scheduler.next()
        #expect(first == line(3))
    }

    @Test func bulkIsNotStarvedByTheLanesAboveIt() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(900), in: .bulk)
        var order: [Data] = []
        let lanes: [Lane] = [.normal, .push, .interactive]
        for id in 1...(OutboundScheduler.fairness + 2) {
            scheduler.enqueue(line(id), in: lanes[id % 3])
            order.append(scheduler.next()!)
        }
        #expect(order.firstIndex(of: line(900)) == OutboundScheduler.fairness)
        // Events do not count against bulk, and still go first when its turn has come.
        scheduler.enqueue(line(901), in: .bulk)
        for id in 20..<(20 + OutboundScheduler.fairness) { scheduler.enqueue(line(id), in: .normal) }
        for _ in 1...OutboundScheduler.fairness { _ = scheduler.next() }
        scheduler.enqueue(line(77), in: .normal)
        scheduler.enqueue(line(78), in: .urgent)
        let turn = [scheduler.next(), scheduler.next(), scheduler.next()]
        #expect(turn == [line(78), line(901), line(27)])
    }

    @Test func aClientThatNeverAcknowledgesIsNeverHeldBack() {
        var scheduler = OutboundScheduler()
        for id in 1...10 { scheduler.enqueue(line(id, bytes: 500_000), in: .bulk) }
        let sent = (1...10).compactMap { _ in scheduler.next() }
        #expect(sent.count == 10)
        #expect(scheduler.window == nil)
        #expect(scheduler.inFlight == 5_000_000)
    }

    @Test func anAcknowledgingClientGetsAWindowOfUnacknowledgedBytes() {
        var scheduler = OutboundScheduler()
        scheduler.acknowledge(0, at: start)
        let size = FlowWindow.minimumBytes / 2
        for id in 1...4 { scheduler.enqueue(line(id, bytes: size), in: .normal) }
        // Two lines fill the window.
        let filled = [scheduler.next(), scheduler.next(), scheduler.next()]
        #expect(filled == [line(1, bytes: size), line(2, bytes: size), nil])
        #expect(scheduler.inFlight == Int64(FlowWindow.minimumBytes))

        // Urgent and interactive lines may still go, up to their reserve; a pong always.
        let reserve = OutboundScheduler.urgentReserveBytes
        scheduler.enqueue(line(50), in: .urgent)
        scheduler.enqueue(line(51, bytes: reserve - 300), in: .interactive)
        scheduler.enqueue(line(52, bytes: 300), in: .interactive)
        let reserved = [scheduler.next(), scheduler.next(), scheduler.next()]
        #expect(reserved == [line(50), line(51, bytes: reserve - 300), nil])
        scheduler.enqueuePong(line(60))
        let pong = scheduler.next()
        #expect(pong == line(60))
        // A push has no reserve, and what waits above it is not overtaken.
        scheduler.enqueue(line(70), in: .push)
        let held = scheduler.next()
        #expect(held == nil)

        scheduler.acknowledge(scheduler.written, at: start + .milliseconds(10))
        #expect(scheduler.inFlight == 0)
        let released = [scheduler.next(), scheduler.next(), scheduler.next()]
        #expect(released == [line(52, bytes: 300), line(70), line(3, bytes: size)])
    }

    @Test func aLineLargerThanTheWindowGoesAloneAndNeverDeadlocks() {
        var scheduler = OutboundScheduler()
        scheduler.acknowledge(0, at: start)
        scheduler.enqueue(line(1, bytes: 900_000), in: .bulk)
        scheduler.enqueue(line(2, bytes: 900_000), in: .bulk)
        let first = [scheduler.next(), scheduler.next()]
        #expect(first == [line(1, bytes: 900_000), nil])
        // Less than one acknowledgement step left on the way: the next line may start, so
        // the host never waits for an acknowledgement the client does not owe.
        scheduler.acknowledge(900_000 - Int64(LinkAck.ackEveryBytes) + 1, at: start + .seconds(1))
        let second = scheduler.next()
        #expect(second == line(2, bytes: 900_000))
    }

    /// The count comes from the other Mac: one that goes backwards or beyond what was
    /// written is ignored, so a client can neither stall the host nor open the window.
    @Test func anAcknowledgementThatCannotBeTrueIsIgnored() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(1, bytes: 1_000), in: .normal)
        _ = scheduler.next()
        let verdicts = [1_001, -1, Int64.max, Int64.min, 600, 599].map { scheduler.acknowledge($0, at: start) }
        #expect(verdicts == [false, false, false, false, true, false])
        #expect(scheduler.acknowledged == 600)
        #expect(scheduler.inFlight == 400)
        var untouched = OutboundScheduler()
        untouched.acknowledge(5, at: start)
        #expect(untouched.window == nil)
    }

    @Test func finishingKeepsOnlyTheLastWord() {
        var scheduler = OutboundScheduler()
        scheduler.acknowledge(0, at: start)
        scheduler.enqueue(line(1, bytes: FlowWindow.minimumBytes + OutboundScheduler.urgentReserveBytes), in: .normal)
        _ = scheduler.next()
        for lane in Lane.allCases { scheduler.enqueue(line(lane.rawValue + 10), in: lane) }
        scheduler.enqueuePong(line(5))
        scheduler.finish(with: line(99))
        // The last word goes whatever the window says: the connection is ending.
        let last = [scheduler.next(), scheduler.next()]
        #expect(last == [line(99), nil])
        #expect(scheduler.isEmpty)
        scheduler.finish(with: nil)
        let nothing = scheduler.next()
        #expect(nothing == nil)
    }
}

/// Measured thresholds over `DegradedLink` (150 ms round trip, 1% loss, about 100 KB/s), for
/// spec §8a.1's degraded column and the audit's findings 1 and 2: what the user waits for
/// while megabytes of history or a download are queued. Each case runs over several seeds.
@Suite struct DegradedLinkFlowTests {
    typealias Lane = OutboundScheduler.Lane
    static let seeds: [UInt64] = [1, 2, 3, 4, 5]

    struct Load {
        var lane: Lane
        var lineBytes: Int
        var text: Bool
    }

    /// History as the host sends it now: timeline messages of at most 64 KiB of JSON.
    static let history = Load(lane: .push, lineBytes: 64 * 1024, text: true)
    /// A download: binary chunks of the size `ChunkPacer` settles on for this link.
    static let download = Load(lane: .bulk, lineBytes: 20_000, text: false)

    /// Feeds 5 MB of `load` as fast as its lane takes it, and a small line in `lane` every
    /// second; returns how long each small line took, and the finished run.
    private func latencies(
        _ link: DegradedLink, of lane: Lane, under load: Load, for limit: Duration
    ) -> (latencies: [Duration], run: DegradedLink.Run) {
        var run = link.run()
        var nextLoad = 0
        let loadLines = 5_000_000 / load.lineBytes
        var probes: [(line: Data, at: Duration)] = []
        var nextProbe: Duration = .seconds(1)
        while run.elapsed < limit {
            while nextLoad < loadLines, run.scheduler.hasRoom(in: load.lane) {
                run.scheduler.enqueue(DegradedLink.line(nextLoad, bytes: load.lineBytes, text: load.text), in: load.lane)
                nextLoad += 1
            }
            if run.elapsed >= nextProbe, run.elapsed < limit - .seconds(3) {
                let line = DegradedLink.line(1_000_000 + probes.count, bytes: 600, text: true)
                run.scheduler.enqueue(line, in: lane)
                probes.append((line, run.elapsed))
                nextProbe += .seconds(1)
            }
            run.step()
        }
        return (probes.map { probe in run.arrivals[probe.line].map { $0 - probe.at } ?? limit }, run)
    }

    private func percentile95(_ values: [Duration]) -> Duration {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
    }

    /// The 95th percentile over every seed's run of 30 s.
    private func percentile95(of lane: Lane, under load: Load, link: DegradedLink = .degraded) -> Duration {
        percentile95(Self.seeds.flatMap { seed -> [Duration] in
            var link = link
            link.seed = seed
            return latencies(link, of: lane, under: load, for: .seconds(30)).latencies
        })
    }

    /// §8a.1: an approval card on screen within 500 ms of the host reading the request.
    @Test func anApprovalCardArrivesWithinHalfASecondWhileHistoryStreams() {
        let p95 = percentile95(of: .urgent, under: Self.history)
        #expect(p95 <= .milliseconds(500), "\(p95)")
    }

    @Test func anApprovalCardArrivesWithinHalfASecondDuringADownload() {
        let p95 = percentile95(of: .urgent, under: Self.download)
        #expect(p95 <= .milliseconds(500), "\(p95)")
    }

    /// §8a.1: the host's confirmation of a send or a decision within 600 ms.
    @Test func aConfirmationArrivesWithinSixHundredMillisecondsUnderEitherLoad() {
        let (history, download) = (percentile95(of: .interactive, under: Self.history), percentile95(of: .interactive, under: Self.download))
        #expect(history <= .milliseconds(600), "\(history)")
        #expect(download <= .milliseconds(600), "\(download)")
    }

    /// What the cap on timeline messages buys: at the old 256 KiB a card waits longer than
    /// the budget, because a line that has started cannot be overtaken.
    @Test func aQuarterMegabyteLineIsWhatTheCapPrevents() {
        let old = Load(lane: .push, lineBytes: 256 * 1024, text: true)
        #expect(percentile95(of: .urgent, under: old) > .milliseconds(500))
    }

    /// The control experiment: the same traffic to a client that does not acknowledge sits
    /// in the 2 MiB between the host and the link, and an approval waits behind all of it.
    @Test func withoutAcknowledgementsTheSameApprovalWaitsBehindTheBacklog() {
        var link = DegradedLink.degraded
        link.clientAcknowledges = false
        #expect(percentile95(of: .urgent, under: Self.download, link: link) > .seconds(10))
    }

    /// Spec §7a row 4 and the audit's finding 1: no reconnect loop on a slow link. For two
    /// minutes of backlog the real `Pinger` never finds the link silent, and the longest
    /// wait between two pongs stays well under its 6 s limit.
    @Test(arguments: seeds)
    func noReconnectForTwoMinutesUnderBacklog(seed: UInt64) {
        var link = DegradedLink.degraded
        link.seed = seed
        var run = link.run()
        var next = 0
        while run.elapsed < .seconds(120) {
            while run.scheduler.hasRoom(in: .push) {
                run.scheduler.enqueue(DegradedLink.line(next, bytes: 64 * 1024, text: true), in: .push)
                next += 1
            }
            run.step()
        }
        #expect(!run.declaredDead)
        // Under load every acknowledgement is a ping, so pongs come far more often than the beat.
        #expect(run.longestPongGap <= .seconds(2), "\(run.longestPongGap)")
        #expect(run.delivered > 300, "\(run.delivered)")
    }

    /// The largest line the host can send (a 1 MiB snapshot, uncompressed here) takes ten
    /// seconds on this link. Bytes still arriving count as life, so the link survives it.
    @Test func aLineThatTakesTenSecondsIsNotSilence() {
        var link = DegradedLink.degraded
        link.clientAcknowledges = false
        var run = link.run()
        run.scheduler.enqueue(DegradedLink.line(1, bytes: 1_000_000), in: .urgent)
        while run.delivered < 1, run.elapsed < .seconds(30) { run.step() }
        #expect(run.elapsed > .seconds(8))
        #expect(!run.declaredDead)
    }

    @Test func aGoodLinkIsNotHeldBack() {
        let load = Load(lane: .bulk, lineBytes: 64 * 1024, text: false)
        let (latencies, run) = latencies(.good, of: .urgent, under: load, for: .seconds(4))
        // 5 MB at 10 MB/s is half a second on the wire; the window may cost a little more.
        let last = DegradedLink.line(5_000_000 / (64 * 1024) - 1, bytes: 64 * 1024)
        #expect((run.arrivals[last] ?? .seconds(99)) <= .milliseconds(1_500))
        #expect(latencies.allSatisfy { $0 <= .milliseconds(100) })
        #expect(run.scheduler.window?.bytes == FlowWindow.maximumBytes)
    }

    @Test func everythingQueuedArrivesInLaneOrder() {
        var run = DegradedLink.degraded.run()
        let lines = (0..<30).map { DegradedLink.line($0, bytes: 20_000) }
        lines.forEach { run.scheduler.enqueue($0, in: .normal) }
        while run.delivered < lines.count, run.elapsed < .seconds(60) { run.step() }
        let arrivals = lines.compactMap { run.arrivals[$0] }
        #expect(arrivals.count == lines.count)
        #expect(arrivals == arrivals.sorted())
        #expect(run.scheduler.isEmpty)
    }
}
