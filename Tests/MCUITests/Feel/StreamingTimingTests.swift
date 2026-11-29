import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Spec §8a.2 on the clock: the main thread's own cost (`PerfHarness`, thread CPU time), so
/// every run counts, the worst one included. The gate allows `FeelBudget.headroom` times
/// each budget (R19). Serialized, so the timings do not compete with one another.
@MainActor
@Suite(.serialized)
struct StreamingTimingTests {
    typealias F = TimelineFixtures
    typealias L = LongConversation

    /// One streamed update as the window pays for it: the store, then the row's Markdown.
    func applyDelta(_ model: AppModel, cache: MarkdownCache, _ more: String = "x") {
        model.applyTimeline(sessionId: L.sessionId, items: [L.grow("m-last", by: more, in: model)], reset: false)
        _ = cache.rendering(for: L.text(of: "m-last", in: model), row: "m-last")
    }

    @Test func applyingAnUpdateAtTheCapFitsTheBudget() {
        let model = L.model(items: 5_000, streaming: "m-last")
        let cache = MarkdownCache()
        applyDelta(model, cache: cache)
        let median = PerfHarness.median { applyDelta(model, cache: cache) }
        #expect(median <= FeelBudget.applyUpdateMedian * FeelBudget.headroom, "median \(median)")
        let worst = PerfHarness.worst { applyDelta(model, cache: cache) }
        #expect(worst <= FeelBudget.applyUpdateWorst * FeelBudget.headroom, "worst \(worst)")
    }

    @Test func costDoesNotGrowWithConversationLength() {
        func cost(items: Int) -> Duration {
            let model = L.model(items: items, streaming: "m")
            let cache = MarkdownCache()
            _ = cache.rendering(for: L.text(of: "m", in: model), row: "m")
            return PerfHarness.fastest(of: 30) {
                model.applyTimeline(sessionId: L.sessionId, items: [L.grow("m", by: "x", in: model)], reset: false)
                _ = cache.rendering(for: L.text(of: "m", in: model), row: "m")
            }
        }
        let small = cost(items: 400)
        let large = cost(items: 5_000)
        // A ratio: stable on any machine. Work per item held would make it 12×.
        #expect(large <= small * 3, "5000 items: \(large), 400 items: \(small)")
    }

    /// A long reply costs what a short one does per update: only the open block is read.
    @Test func costDoesNotGrowWithTheReply() {
        func cost(paragraphs: Int) -> Duration {
            let cache = MarkdownCache()
            var text = (0..<paragraphs).map { "Paragraph \($0) says a little about the grid.\n\n" }.joined() + "The open one"
            _ = cache.rendering(for: text, row: "m")
            return PerfHarness.fastest(of: 30) {
                text += " grows"
                _ = cache.rendering(for: text, row: "m")
            }
        }
        let short = cost(paragraphs: 20)
        let long = cost(paragraphs: 1_000)
        // Fifty times the reply. Parsing all of it again would cost about fifty times as much.
        #expect(long <= short * 4, "1000 paragraphs: \(long), 20 paragraphs: \(short)")
    }

    @Test func twoThousandCharactersPerSecondStayUnderAFrame() {
        let clock = FeelClock()
        let frames = ManualFrames()
        let model = L.model(items: 5_000, streaming: "m-last", clock: clock, frames: frames)
        let cache = MarkdownCache()
        let store = model.timeline(for: L.sessionId)
        var text = L.text(of: "m-last", in: model)
        _ = cache.rendering(for: text, row: "m-last")
        let version = store.version
        // 60 simulated frames. Each receives the deltas of 16.7 ms (33 characters, in three
        // messages) and applies them once, when the frame ends.
        var work: [(updates: Int, rows: [String], parsed: Int, bytes: Int)] = []
        var streaming = StreamingMarkdown()
        _ = streaming.update(text)
        let timings = PerfHarness.frames(60) { frame in
            let before = store.version
            for piece in 0..<3 {
                let delta = L.delta(frame)
                text += String(delta.dropFirst(piece * 11).prefix(11))
                model.apply(.timeline(sessionId: L.sessionId, items: [F.assistant("m-last", 0, text)], reset: false))
            }
            clock.advance(FeelBudget.frame.timeInterval)
            frames.endFrame()
            _ = cache.rendering(for: L.text(of: "m-last", in: model), row: "m-last")
            let parsed = streaming.advance(to: L.text(of: "m-last", in: model))
            work.append((store.version - before, store.lastBuiltRowIds, parsed, streaming.lastParsedBytes))
        }
        #expect(store.version - version == 60)
        #expect(L.text(of: "m-last", in: model) == text)
        #expect(text.count == L.opening.count + 60 * 33)
        #expect(timings.max()! <= FeelBudget.frame * FeelBudget.headroom, "slowest frame \(timings.max()!)")
        #expect(timings.filter { $0 > FeelBudget.frame * 2 * FeelBudget.headroom }.isEmpty)
        // The same sixty frames as work, which no machine changes: one store update, one
        // row built and one block parsed per frame, and no byte read outside the open
        // paragraph (its 34 bytes at the start, and what streamed since).
        #expect(work.allSatisfy { $0.updates == 1 && $0.rows == ["m-last"] && $0.parsed == 1 })
        #expect(work.enumerated().allSatisfy { $1.bytes == 34 + 33 * ($0 + 1) })
        #expect(work.count == 60)
    }

    @Test func theHeadroomIsFiveInTheGateAndOneWhenStrict() {
        #expect(FeelBudget.headroom(environment: [:]) == 5)
        #expect(FeelBudget.headroom(environment: [FeelBudget.strictVariable: "0"]) == 5)
        #expect(FeelBudget.headroom(environment: [FeelBudget.strictVariable: "1"]) == 1)
        #expect([1, 5].contains(FeelBudget.headroom))
        #expect(FeelBudget.frame.timeInterval == 0.016667)
        #expect(Duration.seconds(600).timeInterval == 600)
        #expect(FeelBudget.clientBytesPerSession == 40 * 1_024 * 1_024)
        #expect(FeelBudget.applyUpdateMedian < FeelBudget.applyUpdateWorst && FeelBudget.applyUpdateWorst < FeelBudget.frame)
        #expect(FeelBudget.warmSwitch < FeelBudget.coldSwitch)
        #expect(FeelBudget.filterKeystroke < FeelBudget.paletteOpen)
        #expect(FeelBudget.hostAnswer < FeelBudget.firstToken && FeelBudget.firstToken <= FeelBudget.approvalCard)
        #expect(FeelBudget.idleTimeline == .seconds(600))
    }

    @Test func signpostsWrapTheWorkAndReturnItsResult() throws {
        #expect(FeelSignpost.interval("test.interval") { 6 * 7 } == 42)
        FeelSignpost.event("test.event")
        struct Failure: Error {}
        #expect(throws: Failure.self) {
            try FeelSignpost.interval("test.throwing") { throw Failure() }
        }
        #expect(FeelSignpost.subsystem == "Octopod" && FeelSignpost.category == "feel")
    }
}
