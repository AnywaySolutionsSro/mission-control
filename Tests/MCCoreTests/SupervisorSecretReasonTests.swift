import MCProtocol
import Testing
@testable import MCCore

/// The supervisor panel withholds the command of a decision the rules escalated for reading
/// a secret; it recognises those by the rules engine's own reason.
struct SupervisorSecretReasonTests {
    @Test func theSupervisorKnowsTheRulesEnginesSecretReason() {
        #expect(SupervisorContext.sensitiveRuleReason == ReadScope.sensitiveReason)
    }
}
