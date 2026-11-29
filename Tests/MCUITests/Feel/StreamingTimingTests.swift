import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Spec §8a.2 on the clock. The gate allows `FeelBudget.headroom` times each budget (R19):
/// the counts in `StreamingWorkTests` and the ratios here are what cannot flake.
/// Serialized, so the timings do not compete with one another.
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
        let timings = PerfHarness.timings(of: 40) { applyDelta(model, cache: cache) }.sorted()
        #expect(timings[20] <= FeelBudget.applyUpdateMedian * FeelBudget.headroom, "median \(timings[20])")
        // The worst of forty, less the two that the machine most likely took.
        #expect(timings[37] <= FeelBudget.applyUpdateWorst * FeelBudget.headroom, "worst \(timings[37])")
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
        let timings = PerfHarness.frames(60) { frame in
            for piece in 0..<3 {
                let delta = L.delta(frame)
                text += String(delta.dropFirst(piece * 11).prefix(11))
                model.apply(.timeline(sessionId: L.sessionId, items: [F.assistant("m-last", 0, text)], reset: false))
            }
            clock.advance(FeelBudget.frame.timeInterval)
            frames.endFrame()
            _ = cache.rendering(for: L.text(of: "m-last", in: model), row: "m-last")
        }
        // At most two store updates per frame: the one that passes, and the hand-out.
        #expect(store.version - version <= 120)
        #expect(L.text(of: "m-last", in: model) == text)
        #expect(text.count == L.opening.count + 60 * 33)
        let limit = FeelBudget.frame * FeelBudget.headroom
        let average = timings.reduce(Duration.zero, +) / 60
        #expect(average <= limit, "average frame \(average)")
        #expect(timings.sorted()[57] <= limit * 2, "slow frame \(timings.sorted()[57])")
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
