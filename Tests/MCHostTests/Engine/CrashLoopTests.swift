import Foundation
import Testing
@testable import MCHost

/// Spec §6.6: three crashes within a minute stop automatic resuming.
@Suite struct CrashLoopTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func note(_ loop: inout CrashLoop, _ now: Date) -> Bool {
        loop.note(at: now)
    }

    @Test func threeCrashesInAMinuteStopAutomaticResuming() {
        var loop = CrashLoop()
        #expect(note(&loop, t0))
        #expect(note(&loop, t0 + 10))
        #expect(!note(&loop, t0 + 20))
        #expect(loop.isLooping(at: t0 + 30))
        // A minute after the second crash only one of them is recent.
        #expect(!loop.isLooping(at: t0 + 70))
        #expect(note(&loop, t0 + 100))
    }

    @Test func theCountStaysSmallAndAClockThatGoesBackKeepsIt() {
        var loop = CrashLoop()
        for second in 0..<1_000 { _ = loop.note(at: t0 + Double(second)) }
        #expect(loop.crashes.count == CrashLoop.limit)
        // A clock that goes back: crashes dated after "now" count for nothing and go.
        var back = CrashLoop()
        #expect(note(&back, t0))
        #expect(note(&back, t0 + 5))
        #expect(!back.isLooping(at: t0 - 1))
        #expect(note(&back, t0 - 3_600))
        #expect(note(&back, t0 - 7_200))
        #expect(back.crashes == [t0 - 7_200])
        // Extreme instants trap nothing.
        var far = CrashLoop()
        #expect(note(&far, .distantFuture))
        #expect(note(&far, .distantPast))
        #expect(!far.isLooping(at: Date(timeIntervalSince1970: .greatestFiniteMagnitude)))
    }
}
