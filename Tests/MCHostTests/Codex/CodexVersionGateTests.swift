import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X1: Octopod supports one Codex minor (spec §4.3). `codex --version` is checked by the
/// inventory, and `initialize`'s `userAgent` again for every process.
struct CodexVersionGateTests {
    @Test func onlyThePinnedMinorPasses() {
        #expect((try? CodexVersionGate.check(versionOutput: "codex-cli 0.172.3").get()) == AgentVersion(0, 172, 3))
        #expect(CodexVersionGate.check(versionOutput: "codex-cli 0.180.0") == .failure(.versionUnsupported(found: "0.180.0", supported: "0.172")))
        #expect(CodexVersionGate.check(versionOutput: "garbage") == .failure(.versionUnsupported(found: "unknown", supported: "0.172")))
    }

    @Test func neighbouringVersionsFail() {
        #expect(CodexVersionGate.check(versionOutput: "codex-cli 0.172.0\n") == .success(AgentVersion(0, 172, 0)))
        for (output, found) in [("codex-cli 0.171.9", "0.171.9"), ("codex-cli 1.172.0", "1.172.0"), ("codex-cli 0.1720.0", "0.1720.0")] {
            #expect(CodexVersionGate.check(versionOutput: output) == .failure(.versionUnsupported(found: found, supported: "0.172")))
        }
        #expect(CodexVersionGate.check(versionOutput: "") == .failure(.versionUnsupported(found: "unknown", supported: "0.172")))
    }

    @Test func theUserAgentOfEachProcessIsCheckedToo() {
        #expect(CodexVersionGate.check(userAgent: "octopod/0.172.0 (Mac OS 26.1.0; arm64) vscode/1.0.0"))
        #expect(CodexVersionGate.check(userAgent: "octopod/0.172.12"))
        #expect(!CodexVersionGate.check(userAgent: "octopod/0.180.0 (Mac OS 0.172.0; arm64)"))
        #expect(!CodexVersionGate.check(userAgent: "octopod (Mac OS 0.172.0)"))
        #expect(!CodexVersionGate.check(userAgent: "garbage"))
        #expect(!CodexVersionGate.check(userAgent: "octopod/" + String(repeating: "9", count: 5_000)))
    }

    @Test func theUserAgentsVersionIsReadForTheFailure() {
        #expect(CodexVersionGate.version(userAgent: "octopod/0.180.0 (Mac OS 26.1.0)") == AgentVersion(0, 180, 0))
        #expect(CodexVersionGate.version(userAgent: "no slash") == nil)
        #expect(CodexVersionGate.version(userAgent: "octopod/") == nil)
    }
}
