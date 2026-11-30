import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The engine's side of a config change card (`HostEngine+ConfigChange`): what a client that
/// opens the thread is told, and the fixed words of each failure.
@Suite(.timeLimit(.minutes(1))) struct ConfigChangeEngineTests {
    typealias F = ConfigChangeFixtures
    typealias Rig = ConfigChangeRig

    @Test func onlyAppliedChangesOfThisMessageAreToldToAClientThatOpensTheThread() async throws {
        try await Rig.with { rig in
            // A message without a change, and a change never applied: nothing to tell.
            try SupervisorStore(store: rig.store).insertGlobal(ThreadMessage(
                id: UUID(), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "hello", at: rig.clock.now,
                ideaId: nil, action: nil), context: nil, runId: nil)
            let action = try await rig.propose(F.threeFiles())
            let id = try rig.store(action)
            let opened = await rig.engine.handle(.openSupervisor, client: ClientOutbox())
            #expect(Self.states(opened).isEmpty)
            // A second message naming the same backup folder is not the one that applied it.
            _ = await rig.engine.handle(.applyConfigChange(messageId: id))
            let other = try rig.store(action)
            let states = Self.states(await rig.engine.handle(.openSupervisor, client: ClientOutbox()))
            #expect(states == [.configChangeState(messageId: id, state: .applied)])
            #expect(!states.contains(.configChangeState(messageId: other, state: .applied)))
        }
    }

    private static func states(_ replies: [ServerMessage]) -> [ServerMessage] {
        replies.filter { reply in
            guard case .configChangeState = reply else { return false }
            return true
        }
    }

    @Test func aFolderNameThatIsNotABackupsCountsAsExpired() async throws {
        try await Rig.with { rig in
            #expect(await rig.engine.isExpired("not-a-backup-folder"))
            #expect(await !rig.engine.isExpired(ConfigBackups.name(for: UUID(), at: rig.clock.now)))
        }
    }

    @Test func eachWriteFailureHasItsOwnWords() {
        #expect(HostEngine.text(of: ConfigWriter.Failure.changedSince("~/.claude/settings.json"))
            == "Not done: ~/.claude/settings.json changed since the card was drawn. The file changed; ask again.")
        #expect(HostEngine.text(of: ConfigWriter.Failure.backupFailed) == HostEngine.configChangeBackupFailed)
        #expect(HostEngine.text(of: ConfigWriter.Failure.writeFailed("~/x")) == "Not done: ~/x could not be written. Every file is as it was.")
    }

    @Test func aChangeOfTheHomeAloneNeedsAHomeThatResolves() async throws {
        try await Rig.with(home: "/nonexistent-octopod-home") { rig in
            let id = try rig.store(try await rig.propose(F.request(F.file("claude-user-settings", edits: [F.disable("b")]))))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.error(HostEngine.configChangeNoHome)])
        }
    }
}
