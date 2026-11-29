import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct FlowWindowTests {
    private let start = ContinuousClock.now

    @Test func startsAtTheMinimumWhichCoversSeveralAcknowledgements() {
        let window = FlowWindow(acknowledged: 0, at: start)
        #expect(window.bytes == FlowWindow.minimumBytes)
        #expect(FlowWindow.minimumBytes == 4 * LinkAck.ackEveryBytes)
    }

    @Test func followsTheDeliveryRateBetweenItsLimits() {
        var window = FlowWindow(acknowledged: 0, at: start)
        // Too soon after the mark to be a sample.
        window.acknowledged(1_000_000, at: start + .milliseconds(100))
        #expect(window.bytes == FlowWindow.minimumBytes)
        // 3 MB in 500 ms is 6 MB/s: a quarter second of it, capped at the maximum.
        window.acknowledged(3_000_000, at: start + .milliseconds(500))
        #expect(window.bytes == FlowWindow.maximumBytes)
        // 1 MB/s for a second: the best of the last samples still rules.
        window.acknowledged(4_000_000, at: start + .milliseconds(1_500))
        #expect(window.bytes == FlowWindow.maximumBytes)
    }

    @Test func aSlowLinkKeepsTheMinimumAndAFastSampleAgesOut() {
        var window = FlowWindow(acknowledged: 0, at: start)
        window.acknowledged(400_000, at: start + .seconds(1))
        #expect(window.bytes == 100_000)
        var total: Int64 = 400_000
        for second in 2...(1 + FlowWindow.samplesKept) {
            total += 100_000
            window.acknowledged(total, at: start + .seconds(second))
        }
        // 100 KB/s: a quarter second of it is under the minimum.
        #expect(window.bytes == FlowWindow.minimumBytes)
    }
}

@Suite struct OutboundSchedulerTests {
    private let start = ContinuousClock.now

    private func line(_ id: Int, bytes: Int = 100) -> Data {
        DegradedLink.line(id, bytes: bytes)
    }

    @Test func urgentLinesAndPongsOvertakeEverythingQueued() {
        var scheduler = OutboundScheduler()
        for id in 1...20 { scheduler.enqueue(line(id, bytes: 700_000), in: .bulk) }
        scheduler.enqueue(line(30), in: .normal)
        scheduler.enqueue(line(40), in: .urgent)
        scheduler.enqueuePong(line(50))
        #expect(!scheduler.isEmpty)
        #expect(scheduler.next() == line(50))
        #expect(scheduler.next() == line(40))
        #expect(scheduler.next() == line(30))
        #expect(scheduler.next() == line(1, bytes: 700_000))
        #expect(scheduler.written == Int64(300 + 700_000))
    }

    @Test func eachLaneKeepsItsOrderAndItsBound() {
        var scheduler = OutboundScheduler()
        #expect(scheduler.isEmpty)
        #expect(scheduler.next() == nil)
        for id in 1...OutboundScheduler.laneCapacity {
            #expect(scheduler.hasRoom(in: .normal))
            scheduler.enqueue(line(id), in: .normal)
        }
        #expect(!scheduler.hasRoom(in: .normal))
        #expect(scheduler.hasRoom(in: .urgent))
        #expect((1...3).map { _ in scheduler.next() } == [line(1), line(2), line(3)])
        #expect(scheduler.hasRoom(in: .normal))
    }

    @Test func onlyTheNewestPongsAreKept() {
        var scheduler = OutboundScheduler()
        for id in 1...(OutboundScheduler.pongCapacity + 2) { scheduler.enqueuePong(line(id)) }
        #expect(scheduler.next() == line(3))
    }

    @Test func bulkIsNotStarvedByASteadyNormalLane() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(900), in: .bulk)
        var order: [Data] = []
        for id in 1...(OutboundScheduler.fairness + 2) {
            scheduler.enqueue(line(id), in: .normal)
            order.append(scheduler.next()!)
        }
        #expect(order.firstIndex(of: line(900)) == OutboundScheduler.fairness)
        // With nothing waiting in bulk the count starts over.
        scheduler.enqueue(line(901), in: .bulk)
        scheduler.enqueue(line(77), in: .normal)
        #expect(scheduler.next() == line(OutboundScheduler.fairness + 2))
    }

    @Test func aClientThatNeverAcknowledgesIsNeverHeldBack() {
        var scheduler = OutboundScheduler()
        for id in 1...10 { scheduler.enqueue(line(id, bytes: 500_000), in: .bulk) }
        #expect((1...10).allSatisfy { _ in scheduler.next() != nil })
        #expect(scheduler.window == nil)
        #expect(scheduler.inFlight == 5_000_000)
    }

    @Test func anAcknowledgingClientGetsAWindowOfUnacknowledgedBytes() {
        var scheduler = OutboundScheduler()
        scheduler.acknowledge(0, at: start)
        let size = FlowWindow.minimumBytes / 2
        for id in 1...4 { scheduler.enqueue(line(id, bytes: size), in: .normal) }
        // Two lines fill the window.
        #expect(scheduler.next() == line(1, bytes: size))
        #expect(scheduler.next() == line(2, bytes: size))
        #expect(scheduler.next() == nil)
        #expect(scheduler.inFlight == Int64(FlowWindow.minimumBytes))

        // An urgent line may still go, up to its reserve; a pong always.
        scheduler.enqueue(line(50), in: .urgent)
        #expect(scheduler.next() == line(50))
        scheduler.enqueue(line(51, bytes: OutboundScheduler.urgentReserveBytes - 200), in: .urgent)
        scheduler.enqueue(line(52, bytes: 200), in: .urgent)
        #expect(scheduler.next() == line(51, bytes: OutboundScheduler.urgentReserveBytes - 200))
        #expect(scheduler.next() == nil)
        scheduler.enqueuePong(line(60))
        #expect(scheduler.next() == line(60))

        scheduler.acknowledge(scheduler.written, at: start + .milliseconds(10))
        #expect(scheduler.inFlight == 0)
        #expect(scheduler.next() == line(52, bytes: 200))
        #expect(scheduler.next() == line(3, bytes: size))
    }

    @Test func aLineLargerThanTheWindowGoesAloneAndNeverDeadlocks() {
        var scheduler = OutboundScheduler()
        scheduler.acknowledge(0, at: start)
        scheduler.enqueue(line(1, bytes: 900_000), in: .bulk)
        scheduler.enqueue(line(2, bytes: 900_000), in: .bulk)
        #expect(scheduler.next() == line(1, bytes: 900_000))
        #expect(scheduler.next() == nil)
        scheduler.acknowledge(900_000, at: start + .seconds(1))
        #expect(scheduler.next() == line(2, bytes: 900_000))
    }

    /// The count comes from the other Mac: one that goes backwards or beyond what was
    /// written is ignored, so a client can neither stall the host nor open the window.
    @Test func anAcknowledgementThatCannotBeTrueIsIgnored() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(1, bytes: 1_000), in: .normal)
        _ = scheduler.next()
        let verdicts = [1_001, -1, 600, 599].map { scheduler.acknowledge($0, at: start) }
        #expect(verdicts == [false, false, true, false])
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
        for lane in OutboundScheduler.Lane.allCases { scheduler.enqueue(line(lane.rawValue + 10), in: lane) }
        scheduler.enqueuePong(line(5))
        scheduler.finish(with: line(99))
        // The last word goes whatever the window says: the connection is ending.
        #expect(scheduler.next() == line(99))
        #expect(scheduler.next() == nil)
        #expect(scheduler.isEmpty)
        scheduler.finish(with: nil)
        #expect(scheduler.next() == nil)
    }
}

/// Measured thresholds over `DegradedLink`, for the audit's findings 1 and 2: what the user
/// waits for (an approval, a pong) while megabytes of history or a download are queued.
@Suite struct DegradedLinkFlowTests {
    /// Feeds 5 MB of timeline-sized lines as fast as the lane takes them, and a small urgent
    /// line every 2 s; returns how long each urgent line took and the finished run.
    private func approvalsUnderBulk(
        _ link: DegradedLink, bulkLane: OutboundScheduler.Lane = .normal, lineBytes: Int = 64 * 1024, for limit: Duration
    ) -> (latencies: [Duration], run: DegradedLink.Run) {
        var run = link.run()
        var nextBulk = 0
        let bulkLines = 5_000_000 / lineBytes
        var approvals: [(line: Data, at: Duration)] = []
        var nextApproval: Duration = .seconds(1)
        while run.elapsed < limit {
            while nextBulk < bulkLines, run.scheduler.hasRoom(in: bulkLane) {
                run.scheduler.enqueue(DegradedLink.line(nextBulk, bytes: lineBytes), in: bulkLane)
                nextBulk += 1
            }
            if run.elapsed >= nextApproval, run.scheduler.hasRoom(in: .urgent) {
                let line = DegradedLink.line(1_000_000 + approvals.count, bytes: 600)
                run.scheduler.enqueue(line, in: .urgent)
                approvals.append((line, run.elapsed))
                nextApproval += .seconds(2)
            }
            run.step()
        }
        let latencies = approvals.map { approval in run.arrivals[approval.line].map { $0 - approval.at } ?? limit }
        return (latencies, run)
    }

    private func percentile95(_ values: [Duration]) -> Duration {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
    }

    /// The budget: an approval within a second while megabytes of history stream. It holds
    /// for lines up to 64 KiB; a line that has started cannot be overtaken.
    @Test(arguments: [8, 16, 32, 64])
    func anApprovalArrivesWithinASecondWhileHistoryStreamsOverADegradedLink(kibibytes: Int) {
        let (latencies, run) = approvalsUnderBulk(.degraded, lineBytes: kibibytes * 1024, for: .seconds(40))
        #expect(latencies.count == 20)
        #expect(percentile95(latencies) <= .seconds(1))
        // The bound holds because little is ever on the way, not because little was sent.
        #expect(run.scheduler.inFlight <= Int64(FlowWindow.maximumBytes))
        #expect(run.delivered > 40)
    }

    /// The largest lines the host sends today (a 256 KiB timeline chunk) cost more, and
    /// still far less than without flow control.
    @Test func evenQuarterMegabyteLinesKeepAnApprovalUnderFourSeconds() {
        let (latencies, _) = approvalsUnderBulk(.degraded, lineBytes: 256 * 1024, for: .seconds(40))
        #expect(percentile95(latencies) <= .seconds(4))
    }

    @Test func anApprovalOvertakesADownloadOfLargeChunks() {
        let (latencies, _) = approvalsUnderBulk(.degraded, bulkLane: .bulk, lineBytes: 64 * 1024, for: .seconds(40))
        #expect(percentile95(latencies) <= .seconds(1))
    }

    /// The control experiment: the same traffic to a client that does not acknowledge sits
    /// in the 2 MiB between the host and the link, and an approval waits behind all of it.
    @Test func withoutAcknowledgementsTheSameApprovalWaitsBehindTheBacklog() {
        var link = DegradedLink.degraded
        link.clientAcknowledges = false
        let (latencies, _) = approvalsUnderBulk(link, for: .seconds(40))
        #expect(percentile95(latencies) > .seconds(10))
    }

    @Test func pongsKeepComingUnderBacklogSoTheLinkIsNotDeclaredDead() {
        let (_, run) = approvalsUnderBulk(.degraded, for: .seconds(40))
        // Every acknowledgement is a ping; the heartbeat alone sends one every 2 s.
        #expect(run.pongsDelivered >= 19)
    }

    @Test func aGoodLinkIsNotHeldBack() {
        let (latencies, run) = approvalsUnderBulk(.good, for: .seconds(3))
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
