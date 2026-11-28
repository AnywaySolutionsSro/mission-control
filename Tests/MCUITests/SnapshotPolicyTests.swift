import Foundation
import Testing

@Suite struct SnapshotPolicyTests {
    @Test func comparesOnlyOnTheRecordedVersion() {
        #expect(SnapshotPolicy.shouldCompare(recorded: "27.2", current: "27.2", environment: [:]))
        #expect(!SnapshotPolicy.shouldCompare(recorded: "27.2", current: "27.3", environment: [:]))
        #expect(!SnapshotPolicy.shouldCompare(recorded: "27.2", current: "28.0", environment: [:]))
    }

    @Test func aMissingRecordNeverCompares() {
        #expect(!SnapshotPolicy.shouldCompare(recorded: nil, current: "27.2", environment: [:]))
    }

    @Test func renderOnlyOverridesAMatch() {
        #expect(!SnapshotPolicy.shouldCompare(recorded: "27.2", current: "27.2", environment: ["MC_SNAPSHOT_RENDER_ONLY": "1"]))
        #expect(SnapshotPolicy.shouldCompare(recorded: "27.2", current: "27.2", environment: ["MC_SNAPSHOT_RENDER_ONLY": "0"]))
    }

    @Test func theRecordFileIsReadAndMatchesThisFormat() throws {
        let recorded = try #require(SnapshotPolicy.recordedOn())
        #expect(recorded.wholeMatch(of: /\d+\.\d+/) != nil)
        #expect(SnapshotPolicy.currentOS().wholeMatch(of: /\d+\.\d+/) != nil)
    }
}
