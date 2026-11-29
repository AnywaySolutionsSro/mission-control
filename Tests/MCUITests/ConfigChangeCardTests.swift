import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum ConfigChangeFixtures {
    static let folder = "2026-11-29T10-42-07Z-1a2b3c4d"

    static func file(
        _ path: String, target: String = "claude-user-settings", isNew: Bool = false, executable: Bool = false, diff: String? = nil
    ) -> ConfigFileChange {
        ConfigFileChange(
            target: target, displayPath: path, isNew: isNew, executable: executable,
            diff: diff ?? "--- \(path)\n+++ \(path)\n@@ -1,2 +1,2 @@\n {\n-  \"timeout\": 5\n+  \"timeout\": 10\n",
            baseSHA256: isNew ? nil : String(repeating: "a", count: 64), newSHA256: String(repeating: "b", count: 64))
    }

    static let long = "--- ~/.codex/config.toml\n+++ ~/.codex/config.toml\n@@ -1,3 +1,14 @@\n model = ‹redacted›\n"
        + (1...12).map { "+line \($0)\n" }.joined()

    static func message(_ n: Int, _ files: [ConfigFileChange], folder: String = folder) -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(700 + n), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "Here is the fix.",
            at: Fixtures.ago(Double(300 - n)), ideaId: nil, action: .configChange(files: files, backupFolder: folder))
    }
}

/// S18: the doctor's config change card. Apply sends only the message id, and only once the
/// whole diff was opened; after the host applied it the card shows Applied and Undo.
@MainActor
struct ConfigChangeCardTests {
    typealias C = ConfigChangeFixtures
    let sent = SentMessages()

    func model(_ messages: [ThreadMessage], signer: FakePresenceSigner? = nil) -> AppModel {
        let model = Models.supervisorPanel(thread: SupervisorPanelFixtures.thread + messages) { $0.presenceSigner = signer }
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    func proposal(_ model: AppModel, _ id: UUID) throws -> ConfigChangeProposalModel {
        try #require(model.supervisorPanel.thread.first { $0.id == id }?.actions.configChange)
    }

    @Test func theClickSendsOnlyTheMessageIdAndTheHostAppliesWhatItStored() throws {
        let message = C.message(1, [C.file("~/.claude/settings.json")])
        let model = model([message])
        ConfigChangeCard(model: model, messageId: message.id, proposal: try proposal(model, message.id)).apply()
        #expect(sent.all == [.applyConfigChange(messageId: message.id)])
    }

    @Test func afterApplyTheCardShowsAppliedAndUndo() throws {
        let message = C.message(2, [C.file("~/.claude/settings.json")])
        let model = model([message])
        let card = ConfigChangeCard(model: model, messageId: message.id, proposal: try proposal(model, message.id))
        model.apply(.configChangeState(messageId: message.id, state: .applied))
        #expect(model.configChangeState(message.id) == .applied)
        card.apply()
        #expect(sent.all.isEmpty)
        card.undo()
        #expect(sent.all == [.undoConfigChange(messageId: message.id)])
        model.apply(.configChangeState(messageId: message.id, state: .undone))
        model.undoConfigChange(messageId: message.id)
        #expect(sent.all.count == 1)
    }

    @Test func nothingIsSentWhileTheHostIsNotThere() throws {
        let message = C.message(3, [C.file("~/.claude/settings.json")])
        let model = model([message])
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.canChangeConfig)
        model.applyConfigChange(messageId: message.id)
        model.undoConfigChange(messageId: message.id)
        #expect(sent.all.isEmpty)
    }

    @Test func aLaptopSignsTheClick() async throws {
        let message = C.message(4, [C.file("~/.claude/settings.json")])
        let signer = FakePresenceSigner()
        let model = model([message], signer: signer)
        #expect(model.configChangeNeedsPresence)
        model.applyConfigChange(messageId: message.id)
        for _ in 0..<200 where sent.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(signer.signed == [.configChange(messageId: message.id, undo: false, newHashes: [String(repeating: "b", count: 64)])])
        guard case .applyConfigChange(message.id, let proof?)? = sent.all.first else {
            Issue.record("expected a signed apply")
            return
        }
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        model.apply(.configChangeState(messageId: message.id, state: .applied))
        model.undoConfigChange(messageId: message.id)
        for _ in 0..<200 where sent.all.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(signer.signed.last == .configChange(messageId: message.id, undo: true, newHashes: [String(repeating: "b", count: 64)]))
    }

    @Test func applyWorksOnlyOnceTheWholeDiffWasOpened() throws {
        let message = C.message(5, [C.file("~/.codex/config.toml", diff: C.long)])
        let model = model([message])
        let proposal = try proposal(model, message.id)
        // "Show all" on the card keeps the opened text (its state); the gate below is what it checks.
        ConfigChangeCard(model: model, messageId: message.id, proposal: proposal).expand()
        var gate = FullTextGate(proposal.diff, intact: proposal.intact, layout: .fits)
        #expect(gate.needsExpanding && !ConfigChangeCard.canApply(gate: gate, model: model))
        gate.expand()
        #expect(ConfigChangeCard.canApply(gate: gate, model: model))
        model.apply(.reconnecting(attempt: 1))
        #expect(!ConfigChangeCard.canApply(gate: gate, model: model))
    }

    @Test func theModelListsEachFileAndRefusesWhatItCannotShow() throws {
        let files = [
            C.file("~/.claude/settings.json"),
            C.file("~/code/demo/AGENTS.md", isNew: true, diff: "--- a\n+++ a\n@@ -0,0 +1 @@\n+x\n"),
            C.file("~/code/demo/hook.sh", isNew: true, executable: true, diff: "--- a\n+++ a\n@@ -0,0 +1,2 @@\n+x\n+y\n"),
            C.file("~/code/demo/CLAUDE.md", diff: "--- a\n+++ a\n@@ -1 +1 @@\n-x\n"),
        ]
        let model = try #require(ConfigChangeProposalModel(.configChange(files: files, backupFolder: C.folder)))
        #expect(model.files.map(\.summary) == ["2 lines changed", "new file · 1 line", "new file · 2 lines · will be executable", "1 line changed"])
        #expect(model.intact && model.diff + "\n" == files.map(\.diff).joined() && model.backupFolder == C.folder)
        #expect(ConfigChangeProposalModel(.configChange(files: [C.file("~/a", diff: "+x")], backupFolder: C.folder))?.diff == "+x")
        #expect(ConfigChangeProposalModel(.configChange(files: [], backupFolder: C.folder)) == nil)
        #expect(ConfigChangeProposalModel(.configChange(files: files + files, backupFolder: C.folder)) == nil)
        #expect(ConfigChangeProposalModel(.configChange(files: [C.file("~/a\u{202E}b")], backupFolder: C.folder)) == nil)
        #expect(ConfigChangeProposalModel(.configChange(files: [C.file("~/a")], backupFolder: "x\u{1B}y")) == nil)
        #expect(ConfigChangeProposalModel(.replyToSession(sessionId: "s", text: "x")) == nil)
        let hidden = try #require(ConfigChangeProposalModel(.configChange(files: [C.file("~/a", diff: "+a\u{200B}b\n")], backupFolder: C.folder)))
        #expect(!hidden.intact)
        let big = try #require(ConfigChangeProposalModel(.configChange(
            files: [C.file("~/a", diff: String(repeating: "+x\n", count: 30_000))], backupFolder: C.folder)))
        #expect(!big.intact)
    }

    @Test func aChangeToInstructionsOrToTheRepositorySaysSo() throws {
        let user = try #require(ConfigChangeProposalModel(.configChange(files: [C.file("~/.claude/settings.json")], backupFolder: C.folder)))
        #expect(!user.changesInstructions && !user.sharedWithRepository && user.newHashes == [String(repeating: "b", count: 64)])
        let local = try #require(ConfigChangeProposalModel(.configChange(
            files: [C.file("~/p/.claude/settings.local.json", target: "claude-project-local-settings")], backupFolder: C.folder)))
        #expect(!local.sharedWithRepository)
        let mcp = try #require(ConfigChangeProposalModel(.configChange(files: [C.file("~/p/.mcp.json", target: "project-mcp")], backupFolder: C.folder)))
        #expect(mcp.sharedWithRepository && !mcp.changesInstructions)
        let agents = try #require(ConfigChangeProposalModel(.configChange(files: [C.file("~/p/AGENTS.md", target: "agents-md")], backupFolder: C.folder)))
        #expect(agents.sharedWithRepository && agents.changesInstructions)
    }

    @Test func aChangeWithoutItsMessageOrTooOldSendsNothing() throws {
        let message = C.message(7, [C.file("~/.claude/settings.json")])
        let model = model([message])
        model.applyConfigChange(messageId: UUID())
        model.apply(.configChangeState(messageId: message.id, state: .expired))
        model.applyConfigChange(messageId: message.id)
        model.undoConfigChange(messageId: message.id)
        #expect(sent.all.isEmpty)
        model.supervisorPanel.configChanges[UUID()] = .applied
        model.undoConfigChange(messageId: UUID())
        #expect(sent.all.isEmpty)
    }

    @Test func theCardIsDrawnInThePanelOnly() throws {
        let message = C.message(6, [C.file("~/.claude/settings.json")])
        let model = model([message])
        let actions = try #require(model.supervisorPanel.thread.first { $0.id == message.id }?.actions)
        #expect(ThreadActionCards.kinds(actions, surface: .panel) == [.configChange])
        #expect(ThreadActionCards.kinds(actions, surface: .project).isEmpty)
        #expect(ConfigChangeCard.title(try proposal(model, message.id)) == "Proposed change · 1 file")
        #expect(ConfigChangeCard.backupLine(try proposal(model, message.id))
            == "Backup: config-backups/\(C.folder) in Octopod's data folder (kept 30 days)")
    }
}

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct ConfigChangeCardSnapshotTests {
    typealias C = ConfigChangeFixtures

    @Test func theCardShowsFilesTheWholeDiffTheBackupFolderAndApplyOnlyAfterShowAll() throws {
        let proposed = C.message(10, [C.file("~/.claude/settings.json"), C.file("~/code/demo/AGENTS.md", isNew: true,
            diff: "--- ~/code/demo/AGENTS.md\n+++ ~/code/demo/AGENTS.md\n@@ -0,0 +1 @@\n+Run the tests.\n")])
        let long = C.message(11, [C.file("~/.codex/config.toml", diff: C.long)])
        let applied = C.message(12, [C.file("~/.claude/settings.json")])
        let undone = C.message(13, [C.file("~/.claude/settings.json")])
        let expired = C.message(14, [C.file("~/.claude/settings.json")])
        let instructions = C.message(15, [C.file("~/code/demo/CLAUDE.md", target: "claude-md", diff: "--- ~/code/demo/CLAUDE.md\n+++ ~/code/demo/CLAUDE.md\n@@ -1 +1,2 @@\n # Notes\n+Run the tests first.\n")])
        let signer = FakePresenceSigner()
        let model = Models.supervisorPanel(thread: [proposed, long, applied, undone, expired, instructions]) { $0.presenceSigner = signer }
        model.apply(.configChangeState(messageId: applied.id, state: .applied))
        model.apply(.configChangeState(messageId: undone.id, state: .undone))
        model.apply(.configChangeState(messageId: expired.id, state: .expired))
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(model.supervisorPanel.thread) { message in
                    ThreadActionCards(model: model, messageId: message.id, proposals: message.actions, surface: .panel)
                }
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 2_200), named: "config-change-cards")
    }
}
