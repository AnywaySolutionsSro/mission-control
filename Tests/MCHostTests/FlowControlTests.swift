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

    @Test func beforeTheLinkIsMeasuredNothingIsHeldBackByTime() {
        let window = FlowWindow(acknowledged: 0, at: start)
        #expect(window.rate == nil && !window.isAtFloor)
        // No rate: one usual piece may be on the way, within the window.
        #expect(window.pieceBytes == LineParts.splitAbove)
        #expect(window.admissionBytes == min(LineParts.splitAbove, window.bytes))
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

    /// The count comes from the other Mac. One that goes backwards is ignored, so a client
    /// cannot shut the window on the host.
    @Test func anAcknowledgementThatGoesBackwardsIsIgnored() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(1, bytes: 1_000), in: .normal)
        _ = scheduler.next()
        let verdicts = [-1, Int64.min, 600, 599, 600].map { scheduler.acknowledge($0, at: start) }
        #expect(verdicts == [.ignored, .ignored, .accepted, .ignored, .accepted])
        #expect(scheduler.acknowledged == 600)
        #expect(scheduler.inFlight == 400)
        var untouched = OutboundScheduler()
        untouched.acknowledge(-5, at: start)
        #expect(untouched.window == nil)
    }

    /// Review round 2, N3, the "unlimited" drift: a client that counts more than was
    /// written. Ignoring it would shut the window for good and mute the stream, so it is
    /// taken as "everything written" and reported: events keep flowing.
    @Test func anAcknowledgementBeyondWhatWasWrittenCountsAsEverything() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(1, bytes: 1_000), in: .urgent)
        _ = scheduler.next()
        var client: Int64 = 1_000
        let exact = scheduler.acknowledge(client, at: start)
        #expect(exact == .accepted)
        client += 1 // the client now counts one byte the host never wrote
        var sent = 0
        var clamped = 0
        for round in 0..<200 {
            scheduler.enqueue(line(round + 10, bytes: 600), in: .urgent)
            if let line = scheduler.next() {
                client += Int64(line.count)
                sent += 1
            }
            if scheduler.acknowledge(client, at: start + .seconds(round + 1)) == .clamped { clamped += 1 }
        }
        #expect(sent == 200)
        #expect(clamped == 200)
        #expect(scheduler.inFlight == 0)
        #expect(!scheduler.isMute)
        let huge = [Int64.max, 1 << 50].map { scheduler.acknowledge($0, at: start) }
        #expect(huge == [.clamped, .clamped])
        #expect(scheduler.acknowledged == scheduler.written)
    }

    /// N3, the "mute" drift: a client that counts less than was written. Its
    /// acknowledgements never empty the window, lines wait for good, and after
    /// `stalledPingLimit` pings that bring nothing new the stream is declared mute.
    @Test func aWindowThatNeverOpensAgainIsDeclaredMute() {
        var scheduler = OutboundScheduler()
        scheduler.acknowledge(0, at: start)
        scheduler.enqueue(line(1, bytes: 40_000), in: .normal)
        scheduler.enqueue(line(2), in: .normal)
        let first = [scheduler.next(), scheduler.next()]
        #expect(first == [line(1, bytes: 40_000), nil])
        // The client lost count of 30 KB: it acknowledges 10 KB, again and again.
        for ping in 1..<OutboundScheduler.stalledPingLimit {
            let verdict = scheduler.acknowledge(10_000, at: start + .seconds(2 * ping))
            #expect(verdict == .accepted)
            #expect(!scheduler.isMute)
            let held = scheduler.next()
            #expect(held == nil)
        }
        scheduler.acknowledge(10_000, at: start + .seconds(60))
        scheduler.acknowledge(10_000, at: start + .seconds(62))
        #expect(scheduler.isMute)
        // Progress, however late, clears it.
        scheduler.acknowledge(10_001, at: start + .seconds(64))
        #expect(!scheduler.isMute)
    }

    /// The same pings to a window that is merely idle, or full with nothing waiting, are
    /// not a stall: a quiet link acknowledges the same count for hours.
    @Test func repeatedAcknowledgementsOnAnIdleLinkAreNotAStall() {
        var scheduler = OutboundScheduler()
        scheduler.enqueue(line(1, bytes: 40_000), in: .normal)
        _ = scheduler.next()
        for ping in 0..<(3 * OutboundScheduler.stalledPingLimit) {
            scheduler.acknowledge(10_000, at: start + .seconds(2 * ping))
            _ = scheduler.next()
        }
        #expect(!scheduler.isMute)
        #expect(scheduler.count(in: .normal) == 0)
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

/// Measured thresholds over `DegradedLink` (150 ms round trip, 1% loss, about 100 KB/s net),
/// for spec §8a.1's degraded column and the audit's findings 1 and 2: what the user waits
/// for while megabytes of history or a download are queued. The harness and its cases are
/// the ones the review of round 1 ran: 20 seeds, 30 s each, a probe every second.
@Suite struct DegradedLinkFlowTests {
    typealias Lane = OutboundScheduler.Lane
    static let seeds: [UInt64] = Array(1...20)

    struct Load {
        var lane: Lane
        var lineBytes: Int
        var text: Bool
    }

    /// History as the host sends it: timeline messages of at most 32 KiB of JSON.
    static let history = Load(lane: .push, lineBytes: 32 * 1024, text: true)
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
    private func percentile95(
        of lane: Lane, under load: Load, stall: Duration = .milliseconds(225), compression: Int = 3,
        change: (inout DegradedLink) -> Void = { _ in }
    ) -> Duration {
        percentile95(Self.seeds.flatMap { seed -> [Duration] in
            var link = DegradedLink.degraded(stall: stall, seed: seed, textCompression: compression)
            change(&link)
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

    /// §8a.1: `@` file results within 700 ms of the last keystroke on the degraded link. The
    /// answer (`fileMatches`) is the reply to an interactive request (`searchFiles`), so it
    /// takes the interactive lane; to its p95 under history come the 60 ms debounce and the
    /// request's own way to the Studio, one way plus a lost segment's stall.
    @Test func mentionFileResultsArriveWithinSevenHundredMillisecondsWhileHistoryStreams() {
        let link = DegradedLink.degraded
        let reply = percentile95(of: .interactive, under: Self.history)
        let total = .milliseconds(60) + link.oneWayDelay + link.retransmitStall + reply
        #expect(total <= .milliseconds(700), "\(total)")
        #expect(!ClientMessage.searchFiles(sessionId: "s", query: "a", requestId: UUID()).isSlowRequest)
    }

    /// The budget is asserted at a 225 ms stall and 3x compression. These are the harder
    /// cases the review asked to have on record: a full retransmission timeout per loss
    /// (300 ms) and JSON that only halves. The card still makes its 500 ms in each.
    @Test(arguments: [(300, 3), (225, 2), (300, 2)])
    func theBudgetAlsoHoldsWithALongerStallOrWeakerCompression(stall: Int, compression: Int) {
        let history = percentile95(of: .urgent, under: Self.history, stall: .milliseconds(stall), compression: compression)
        let download = percentile95(of: .urgent, under: Self.download, stall: .milliseconds(stall), compression: compression)
        #expect(history <= .milliseconds(500), "\(history)")
        #expect(download <= .milliseconds(500), "\(download)")
    }

    /// What the cap on timeline messages buys: at the old 256 KiB a card waits longer than
    /// the budget, because a line that has started cannot be overtaken.
    @Test func aQuarterMegabyteLineIsWhatTheCapPrevents() {
        let old = Load(lane: .push, lineBytes: 256 * 1024, text: true)
        #expect(percentile95(of: .urgent, under: old) > .milliseconds(500))
    }

    /// A client that does not join pieces (`ClientFeature.lineParts`) gets a diff as one line
    /// of up to 512 KiB, and a card behind one waits about two seconds. In pieces it does not
    /// (`LongLinePieceTests`).
    @Test func aCardBehindAHalfMegabyteDiffWaitsAboutTwoSeconds() {
        let diffs = Load(lane: .bulk, lineBytes: 512 * 1024, text: true)
        let p95 = percentile95(of: .urgent, under: diffs)
        #expect(p95 > .seconds(1) && p95 < .seconds(3), "\(p95)")
    }

    /// The control experiment: the same traffic to a client that does not acknowledge sits
    /// in the 2 MiB between the host and the link, and an approval waits behind all of it.
    @Test func withoutAcknowledgementsTheSameApprovalWaitsBehindTheBacklog() {
        let p95 = percentile95(of: .urgent, under: Self.download) { $0.clientAcknowledges = false }
        #expect(p95 > .seconds(10))
    }

    /// Spec §7a row 4 and the audit's finding 1: no reconnect loop on a slow link. For two
    /// minutes of backlog the real `Pinger` never finds the link silent, and the longest
    /// wait between two pongs stays well under its 6 s limit.
    @Test(arguments: seeds.prefix(5))
    func noReconnectForTwoMinutesUnderBacklog(seed: UInt64) {
        var run = DegradedLink.degraded(stall: .milliseconds(225), seed: seed).run()
        var next = 0
        while run.elapsed < .seconds(120) {
            while run.scheduler.hasRoom(in: .push) {
                run.scheduler.enqueue(DegradedLink.line(next, bytes: 32 * 1024, text: true), in: .push)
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

    /// Review round 3, I1: the largest logo (533 KiB as base64) on a 15 KB/s link takes
    /// 36 s, with other lines waiting behind it. The acknowledgements carry the bytes of the
    /// line as it arrives, so the host sees progress and never declares the stream mute.
    @Test func aHalfMegabyteLineAtFifteenKilobytesASecondIsNotMute() {
        var run = DegradedLink(bytesPerSecond: 15_000, oneWayDelay: .milliseconds(75), lossPerSegment: 0).run()
        let logo = DegradedLink.line(1, bytes: 533 * 1024)
        run.scheduler.enqueue(logo, in: .bulk)
        run.scheduler.enqueue(DegradedLink.line(2, bytes: 20_000), in: .normal)
        var everMute = false
        while run.arrivals[logo] == nil, run.elapsed < .seconds(60) {
            run.step()
            everMute = everMute || run.scheduler.isMute
        }
        #expect(run.elapsed > .seconds(35))
        #expect(!everMute)
        #expect(!run.declaredDead)
        #expect(run.scheduler.acknowledged > 0)
    }

    /// The control for it: the same slow line with acknowledgements that count finished
    /// lines only (as before this round) does look mute. That is what the byte count fixes.
    @Test func countingFinishedLinesOnlyTheSameLineLooksMute() {
        var scheduler = OutboundScheduler()
        let start = ContinuousClock.now
        scheduler.acknowledge(0, at: start)
        scheduler.enqueue(DegradedLink.line(1, bytes: 533 * 1024), in: .bulk)
        scheduler.enqueue(DegradedLink.line(2, bytes: 20_000), in: .normal)
        _ = scheduler.next()
        for ping in 1...(OutboundScheduler.stalledPingLimit + 1) {
            _ = scheduler.next()
            scheduler.acknowledge(0, at: start + .seconds(2 * ping))
        }
        #expect(scheduler.isMute)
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
