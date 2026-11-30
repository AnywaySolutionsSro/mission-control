import Foundation
import Testing
import MCProtocol
@testable import MCHost

/// N2 (spec §8a.1 MacBook columns, §8a.7, R25): streaming over a slow link. Everything is
/// measured on the link's virtual clock, in bytes and lines, never in wall time.
@Suite(.timeLimit(.minutes(10))) struct DegradedLinkTests {
    /// The spec's degraded link in the plan's terms: 150 ms round trip, 1% loss, 256 kbit/s.
    static let slow = DegradedLink(rtt: .milliseconds(150), loss: 0.01, kbps: 256)
    static let goodLink = DegradedLink(rtt: .milliseconds(20), loss: 0, kbps: 10_000)

    /// One answer of `characters` at 2 000 characters per second, its deltas `deltasPerSecond`
    /// apart: the bytes that reached the client.
    private func bytesSent(
        streaming characters: Int, deltasPerSecond: Int, link: DegradedLink, client: StreamRig.Client = .current
    ) async -> (bytes: Int, result: StreamRig.Result) {
        let seconds = characters / 2_000
        var rig = StreamRig(link: link, client: client)
        rig.answerLength = .seconds(seconds + 60)
        rig.deltaEvery = .milliseconds(1_000 / deltasPerSecond)
        let result = await rig.stream(seconds: seconds, charactersPerSecond: 2_000)
        return (result.bytesReceived, result)
    }

    @Test func aLongAnswerCostsItsLengthNotItsSquare() async {
        let (bytes, result) = await bytesSent(streaming: 20_000, deltasPerSecond: 20, link: .steady)
        // The brief's bound, plus the one whole copy the review ruled for a finished answer.
        #expect(bytes <= 20_000 * 3 + 20_000 * 3 / 2, "\(bytes)")
        #expect(result.wholeItemsHandedOut["a-0"]?.count == 2)
        #expect(result.finalText == result.expectedText)
        #expect(result.expectedText.count == 20_000)
        #expect(result.mismatches == 0)
        // The same answer to an older client, whole each time, even at its slower pace.
        let (older, olderResult) = await bytesSent(streaming: 20_000, deltasPerSecond: 20, link: .steady, client: .older)
        #expect(older > 20_000 * 10, "\(older)")
        #expect(olderResult.finalText == olderResult.expectedText)
    }

    @Test func aSlowClientGetsFewerLargerUpdatesAndNoBacklog() async {
        let r = await StreamRig(link: Self.slow).stream(seconds: 30, charactersPerSecond: 2_000)
        #expect(r.maxQueuedMessages <= 8, "\(r.maxQueuedMessages)")
        #expect(r.updatesPerSecond >= 4, "\(r.updatesPerSecond)")
        #expect(r.finalText == r.expectedText)
        #expect(r.mismatches == 0)
        #expect(!r.cutOff)
        #expect(r.p95(.firstTokenOnScreen) <= .milliseconds(450), "\(r.p95(.firstTokenOnScreen))")
        #expect(r.p95(.approvalCardOnScreen) <= .milliseconds(500), "\(r.p95(.approvalCardOnScreen))")
    }

    /// A link slower than the stream (16 kbit/s, no compression): the pace widens and appends
    /// merge in the outbox, so the host holds only a few lines for the client and never cuts
    /// it off; lines are admitted by time and cut to the link (`FlowWindow.isAtFloor`), so an
    /// approval card still arrives within a second (the review's Minor 3). The client
    /// catches up once the agent stops.
    @Test func aLinkSlowerThanTheStreamGetsFewerUpdatesNotABacklog() async {
        var link = DegradedLink(rtt: .milliseconds(150), loss: 0.01, kbps: 16)
        link.textCompression = 1
        var rig = StreamRig(link: link)
        rig.drain = .seconds(120)
        let r = await rig.stream(seconds: 30, charactersPerSecond: 2_000)
        let fast = await StreamRig(link: Self.goodLink).stream(seconds: 30, charactersPerSecond: 2_000)
        #expect(r.maxQueuedMessages <= 12, "\(r.maxQueuedMessages)")
        #expect(!r.cutOff)
        #expect(r.p95(.approvalCardOnScreen) <= .seconds(1), "\(r.p95(.approvalCardOnScreen))")
        // The first cards too: the floor is found before the stream piles up.
        #expect((r.approvals.prefix(2).max() ?? .zero) <= .seconds(1), "\(r.approvals.prefix(2))")
        #expect(r.updatesPerSecond < fast.updatesPerSecond / 2, "\(r.updatesPerSecond)")
        #expect(r.bytesReceived < fast.bytesReceived, "\(r.bytesReceived) \(fast.bytesReceived)")
        #expect(r.finalText == r.expectedText)
        #expect(r.mismatches == 0)
    }

    @Test func theSameStreamOnAGoodLinkStaysFast() async {
        let r = await StreamRig(link: Self.goodLink).stream(seconds: 30, charactersPerSecond: 2_000)
        #expect(r.updatesPerSecond >= 20, "\(r.updatesPerSecond)")
        #expect(r.median(.firstTokenOnScreen) <= .milliseconds(65), "\(r.median(.firstTokenOnScreen))")
        #expect(r.finalText == r.expectedText)
        #expect(r.maxQueuedMessages <= 2, "\(r.maxQueuedMessages)")
    }

    @Test func anOlderClientStillGetsTheWholeItemAtTheEnd() async {
        let r = await StreamRig(link: Self.slow, client: .older).stream(seconds: 10, charactersPerSecond: 2_000)
        #expect(r.appendsReceived == 0)
        #expect(r.finalText == r.expectedText)
        for (id, times) in r.wholeItemsHandedOut {
            let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
            #expect(gaps.allSatisfy { $0 >= .milliseconds(250) }, "\(id): \(gaps.min() ?? .zero)")
        }
        #expect(r.wholeItemsHandedOut.count == 4)
    }
}

/// The L1 re-review: no line longer than 32 KiB for a client that joins pieces, so a card
/// behind a diff, a logo or a large item makes its 500 ms (20 seeds, 225 ms stall).
@Suite(.timeLimit(.minutes(10))) struct LongLinePieceTests {
    static let seeds: [UInt64] = Array(1...20)

    static func diff(bytes: Int) -> ServerMessage {
        let line = DiffHunkLine(kind: .added, text: String(repeating: "let \"x\" = 1 // café\n", count: 20))
        let count = bytes / 420
        let hunk = DiffHunk(oldStart: 1, oldCount: 0, newStart: 1, newCount: count, section: "", lines: Array(repeating: line, count: count))
        return .fileDiff(FileDiff(sessionId: "s", path: "Sources/Big.swift", base: .head, hunks: [hunk]))
    }

    static func logo(bytes: Int) -> ServerMessage {
        .projectLogo(ProjectLogo(projectPath: "/work/p", hash: "h", png: Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31) })))
    }

    static func item(bytes: Int) -> ServerMessage {
        let text = String(repeating: "A long answer, \"quoted\".\n", count: bytes / 26)
        return .timeline(sessionId: "s", items: [TimelineItem(id: "big", at: Date(timeIntervalSince1970: 0), kind: .assistantText(text: text))], reset: false)
    }

    static func pieces(of message: ServerMessage) throws -> [Data] {
        let line = try #require(ControlServer.encode(message))
        return try #require(LineParts.split(line, id: UUID())).compactMap(ControlServer.encode)
    }

    @Test(arguments: [diff(bytes: 512 * 1_024), logo(bytes: 400 * 1_024), item(bytes: 768 * 1_024)])
    func everyPieceIsAtMostThirtyTwoKilobytesAndTheyJoin(_ message: ServerMessage) throws {
        let parts = try Self.pieces(of: message)
        #expect(parts.count > 10)
        #expect(parts.allSatisfy { $0.count <= LineParts.splitAbove })
        var assembler = LineAssembler()
        var joined: Data?
        for part in parts {
            guard case .linePart(let id, let index, let last, let text) = try LineCodec.decode(ServerMessage.self, from: part)
            else { Issue.record("not a piece"); return }
            joined = try assembler.take(id: id, index: index, last: last, text: text)
        }
        #expect(try LineCodec.decode(ServerMessage.self, from: try #require(joined)) == message)
    }

    /// A 512 KiB diff, a 400 KiB logo (about 533 KiB in base64) and a 768 KiB item, each sent
    /// again and again in its pieces while an approval card goes every second.
    @Test(arguments: [("diff", Lane.bulk), ("logo", Lane.bulk), ("item", Lane.push)])
    func anApprovalCardOvertakesLongLinesInPieces(kind: String, lane: Lane) throws {
        let message = switch kind {
        case "diff": Self.diff(bytes: 512 * 1_024)
        case "logo": Self.logo(bytes: 400 * 1_024)
        default: Self.item(bytes: 768 * 1_024)
        }
        let parts = try Self.pieces(of: message)
        var latencies: [Duration] = []
        for seed in Self.seeds {
            // Base64 hardly compresses: a logo's pieces count at their full size.
            var run = DegradedLink.degraded(stall: .milliseconds(225), seed: seed, textCompression: kind == "logo" ? 1 : 3).run()
            var next = 0
            var probes: [(line: Data, at: Duration)] = []
            var nextProbe = Duration.seconds(1)
            while run.elapsed < .seconds(30) {
                while run.scheduler.hasRoom(in: lane) {
                    run.scheduler.enqueue(parts[next % parts.count], in: lane)
                    next += 1
                }
                if run.elapsed >= nextProbe, run.elapsed < .seconds(27) {
                    let line = StreamRig.approval(probes.count + Int(seed) * 1_000)
                    run.scheduler.enqueue(line, in: .urgent)
                    probes.append((line, run.elapsed))
                    nextProbe += .seconds(1)
                }
                run.step()
            }
            latencies += probes.map { probe in run.arrivals[probe.line].map { $0 - probe.at } ?? .seconds(30) }
        }
        let p95 = StreamRig.Result.percentile(latencies, 0.95)
        #expect(p95 <= .milliseconds(500), "\(kind): \(p95)")
    }

    typealias Lane = OutboundScheduler.Lane
}
