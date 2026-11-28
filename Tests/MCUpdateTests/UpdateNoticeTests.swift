import Testing
@testable import MCUpdate

struct UpdateNoticeTests {
    @Test func noPendingDecisionsMeansNoNotice() {
        #expect(UpdateNotice.pendingDecisions(0) == nil)
        #expect(UpdateNotice.pendingDecisions(-1) == nil)
    }

    @Test func oneDecisionIsSingular() {
        #expect(UpdateNotice.pendingDecisions(1) == "1 decision is pending — it will survive the restart.")
    }

    @Test func severalDecisionsArePlural() {
        #expect(UpdateNotice.pendingDecisions(3) == "3 decisions are pending — they will survive the restart.")
    }
}
