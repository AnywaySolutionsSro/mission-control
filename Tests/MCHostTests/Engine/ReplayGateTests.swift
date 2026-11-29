import Foundation
import Testing
@testable import MCHost

@Suite struct ReplayGateTests {
    @Test func aSessionIsQuietFromBeginUntilItsLastReplayedEvent() {
        var gate = ReplayGate()
        #expect(!gate.suppressesSideEffects("a"))
        gate.begin("a")
        // Before the count is known every event is a replay, and none ends the gate.
        #expect(gate.suppressesSideEffects("a"))
        let r1 = gate.handled("a")
        #expect(!r1)
        #expect(gate.suppressesSideEffects("a"))
        let r2 = gate.expect("a", events: 3)
        #expect(!r2)
        let r3 = gate.handled("a")
        #expect(!r3)
        let r4 = gate.handled("a")
        #expect(!r4)
        #expect(gate.suppressesSideEffects("a"))
        let r5 = gate.handled("a")
        #expect(r5)
        // Shut while the restore is settled; events meanwhile are not counted.
        #expect(gate.suppressesSideEffects("a"))
        let r6 = gate.handled("a")
        #expect(!r6)
        gate.end("a")
        #expect(!gate.suppressesSideEffects("a"))
        #expect(gate.isEmpty)
    }

    @Test func aReplayWithNoEventsEndsAtOnce() {
        var gate = ReplayGate()
        gate.begin("a")
        let r7 = gate.expect("a", events: 0)
        #expect(r7)
        #expect(gate.suppressesSideEffects("a"))
        gate.end("a")
        // A negative count is no count of events either.
        gate.begin("b")
        let r8 = gate.expect("b", events: -4)
        #expect(r8)
        gate.end("b")
        #expect(gate.isEmpty)
    }

    @Test func onlyAGatedSessionIsCountedAndEndIsFinal() {
        var gate = ReplayGate()
        let r9 = gate.expect("x", events: 5)
        #expect(!r9)
        #expect(!gate.suppressesSideEffects("x"))
        gate.begin("a")
        gate.begin("b")
        let r10 = gate.expect("a", events: 1)
        #expect(!r10)
        let r11 = gate.handled("b")
        #expect(!r11)
        #expect(gate.suppressesSideEffects("b"))
        gate.end("b")
        #expect(!gate.suppressesSideEffects("b"))
        let r12 = gate.handled("a")
        #expect(r12)
        gate.end("a")
        #expect(gate.isEmpty)
    }
}
