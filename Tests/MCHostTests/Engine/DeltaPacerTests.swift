import Foundation
import Testing
@testable import MCHost

/// N2, spec §8a.7: adaptive coalescing, 50 ms to 250 ms by the client's backlog.
@Suite struct DeltaPacerTests {
    @Test func thePacerWidensAndNarrows() {
        var p = DeltaPacer()
        #expect(p.interval(backlog: 0) == 0.05)
        #expect(p.interval(backlog: 50) == 0.25)
        #expect(p.current == 0.25)
        #expect(p.interval(backlog: 0) == 0.05)
    }

    @Test func eachTwoWaitingLinesAddFiftyMilliseconds() {
        var p = DeltaPacer()
        let paces = [1, 2, 3, 4, 5, 6, 7, 8, 9].map { p.pace(backlog: $0) }
        #expect(paces == [100, 100, 150, 150, 200, 200, 250, 250, 250].map { Duration.milliseconds($0) })
        #expect(p.pace(backlog: -3) == .milliseconds(50))
    }
}
