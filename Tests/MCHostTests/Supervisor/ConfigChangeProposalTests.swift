import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A host whose agent home is a `DoctorHome` (temporary, never the real one), with a
/// supervisor whose global thread holds the doctor's proposals, and the project `demo`
/// listed.
struct ConfigChangeRig {
    let doctor: DoctorHome
    let store: Store
    let supervisor: SupervisorService
    let engine: HostEngine
    let paths: HostPaths
    let clock = TestDate()

    init(home: String? = nil, listsProject: Bool = true) throws {
        doctor = try DoctorHome()
        try FileManager.default.createDirectory(at: doctor.project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        paths = HostPaths(root: doctor.base.appendingPathComponent("app"))
        try paths.prepare()
        store = try Store(path: ":memory:")
        let project = ProjectInfo(name: "demo", path: doctor.project.path)
        let clock = clock
        supervisor = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { [project] },
            timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { clock.now }, calendar: TestCalendar.utc,
            log: { _ in }, home: doctor.home.path)
        let config = HostConfig(
            projectRoots: [], ntfy: NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "t", enabled: false),
            claudePath: "/opt/claude/bin/claude", tmuxPath: "/opt/homebrew/bin/tmux", explicitProjects: true)
        engine = HostEngine(
            store: store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: ScriptedRunner(), tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: paths, config: listsProject ? config.addingProjects([doctor.project.path]) : config,
            hookBinary: URL(fileURLWithPath: "/opt/mc/bin/mc-hook"), clock: { clock.now }, supervisor: supervisor,
            gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: paths.root), review: ChangeReview.none, home: home ?? doctor.home.path,
            agentEnvironment: { [:] })
    }

    func cleanup() {
        doctor.cleanup()
    }

    /// What the doctor's tool proposes for `request` (it must propose).
    func propose(_ request: JSONValue) async throws -> ThreadAction {
        var allowance = RunAllowance(kind: .doctor)
        let outcome = await SupervisorTools.registry.call(
            DoctorProposalTools.proposeConfigChange, input: request, context: doctor.context(), allowance: &allowance)
        guard case .proposal(.configChange(let files, _, let project)) = outcome else {
            Issue.record("expected a proposal, got \(outcome)")
            throw CancellationError()
        }
        // The tool names the folder by the real time; this host's clock is fixed.
        return .configChange(files: files, backupFolder: ConfigBackups.name(for: UUID(), at: clock.now), projectPath: project)
    }

    /// The doctor's reply carrying `action`, stored in the global thread (or `projectPath`'s).
    @discardableResult
    func store(_ action: ThreadAction, role: ThreadMessage.Role = .supervisor, projectPath: String? = nil) throws -> UUID {
        let ledger = SupervisorStore(store: store)
        let message = ThreadMessage(
            id: UUID(), projectPath: projectPath ?? ThreadMessage.globalThread, role: role, body: "fix", at: clock.now,
            ideaId: nil, action: action)
        if let projectPath {
            try ledger.insert(ThreadMessage(id: message.id, projectPath: projectPath, role: role, body: "fix", at: clock.now, ideaId: nil, action: action), runId: nil)
        } else {
            try ledger.insertGlobal(message, context: nil, runId: nil)
        }
        return message.id
    }

    static func with(home: String? = nil, listsProject: Bool = true, _ body: (ConfigChangeRig) async throws -> Void) async throws {
        let rig = try ConfigChangeRig(home: home, listsProject: listsProject)
        defer { rig.cleanup() }
        try await body(rig)
    }
}

/// S18: the doctor proposes a config change; the user's click applies what the host stored.
@Suite(.timeLimit(.minutes(1))) struct ConfigChangeProposalTests {
    typealias F = ConfigChangeFixtures
    typealias Rig = ConfigChangeRig

    @Test func theProposalToolNeverWrites() async throws {
        try await Rig.with { rig in
            let before = rig.doctor.snapshot()
            let action = try await rig.propose(F.threeFiles())
            #expect(rig.doctor.snapshot() == before)
            guard case .configChange(let files, let folder, let projectPath) = action else {
                Issue.record("not a config change")
                return
            }
            #expect(files.map(\.displayPath) == ["~/.claude/settings.json", "~/code/demo/AGENTS.md", "~/code/demo/CLAUDE.md"])
            #expect(ConfigBackups.date(of: folder) != nil)
            #expect(projectPath == rig.doctor.project.path)
            let userOnly = try await rig.propose(F.request(F.file("claude-user-settings", edits: [F.disable("a")])))
            if case .configChange(_, _, let path) = userOnly { #expect(path == nil) }
        }
    }

    @Test func theToolRefusesWhatThePolicyRefusesAndNeedsAHome() async throws {
        try await Rig.with { rig in
            var allowance = RunAllowance(kind: .doctor)
            let refused = await SupervisorTools.registry.call(
                DoctorProposalTools.proposeConfigChange, input: F.request(F.file("codex-hooks", content: "x")),
                context: rig.doctor.context(), allowance: &allowance)
            #expect(refused == .refused("refused: " + ConfigChangePolicy.Refusal.notAllowed("~/.codex/hooks.json").text))
            var homeless = rig.doctor.context()
            homeless.home = ""
            #expect(await DoctorProposalTools.proposeChange(F.threeFiles(), homeless) == .failure(DoctorProposalTools.noHome))
            #expect(DoctorProposalTools.group.guidance.contains("You cannot change permissions, credentials or environment values"))
        }
    }

    @Test func theClickAppliesWhatTheHostStored() async throws {
        try await Rig.with { rig in
            let action = try await rig.propose(F.threeFiles())
            let id = try rig.store(action)
            let old = try #require(F.read(rig.doctor.settings))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.configChangeState(messageId: id, state: .applied)])
            #expect(F.read(rig.doctor.settings) == F.disabled(old, "tracker"))
            #expect(F.read(rig.doctor.agentsMd) == "# Agents\nUse the test suite.\n")
            // The thread, when a client opens it, says which changes were applied.
            let client = ClientOutbox()
            let replies = await rig.engine.handle(.openSupervisor, client: client)
            #expect(replies.last == .configChangeState(messageId: id, state: .applied))
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id)) == [.configChangeState(messageId: id, state: .undone)])
            #expect(F.read(rig.doctor.settings) == old)
            #expect(!FileManager.default.fileExists(atPath: rig.doctor.agentsMd.path))
            #expect(await rig.engine.handle(.openSupervisor, client: client).last == .configChangeState(messageId: id, state: .undone))
        }
    }

    @Test func anUnknownMessageOrAnotherThreadsOrASecondApplyIsRefused() async throws {
        try await Rig.with { rig in
            let action = try await rig.propose(F.threeFiles())
            let unknown = HostEngine.configChangeUnknown
            #expect(await rig.engine.handle(.applyConfigChange(messageId: UUID())) == [.error(unknown)])
            let inProject = try rig.store(action, projectPath: rig.doctor.project.path)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: inProject)) == [.error(unknown)])
            let fromUser = try rig.store(action, role: .user)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: fromUser)) == [.error(unknown)])
            let other = try rig.store(.replyToSession(sessionId: "s", text: "x"))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: other)) == [.error(unknown)])
            let badFolder = try rig.store(.configChange(files: [], backupFolder: "../x", projectPath: nil))
            #expect(await rig.engine.handle(.undoConfigChange(messageId: badFolder)) == [.error(unknown)])
            let id = try rig.store(action)
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id)) == [.error(HostEngine.configChangeNotApplied)])
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.configChangeState(messageId: id, state: .applied)])
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id))
                == [.configChangeState(messageId: id, state: .applied), .error(HostEngine.configChangeApplied)])
            // A second message naming the same backup folder is not that change.
            let twin = try rig.store(action)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: twin)) == [.error(unknown)])
            #expect(await rig.engine.handle(.undoConfigChange(messageId: twin)) == [.error(HostEngine.configChangeNotApplied)])
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id)) == [.configChangeState(messageId: id, state: .undone)])
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id))
                == [.configChangeState(messageId: id, state: .undone), .error(HostEngine.configChangeUndone)])
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id))
                == [.configChangeState(messageId: id, state: .undone), .error(HostEngine.configChangeUndone)])
            #expect(await rig.engine.handleConfigChange(.ping(nonce: 1)) == [.error("not a config change")])
        }
    }

    @Test func aLaptopNeedsPresenceToApplyOrUndo() async throws {
        try await Rig.with { rig in
            let action = try await rig.propose(F.threeFiles())
            guard case .configChange(let files, _, _) = action else { return }
            let hashes = files.map(\.newSHA256)
            let id = try rig.store(action)
            let laptop = LaptopKey()
            let client = ClientOutbox()
            client.setPresence(.remote(key: laptop.raw))
            let before = rig.doctor.snapshot()
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id), client: client) == [.error(PresenceGate.Refusal.missing.message)])
            let undoProof = try laptop.proof(.configChange(messageId: id, undo: true, newHashes: hashes), at: rig.clock.now)
            let otherContent = try laptop.proof(.configChange(messageId: id, undo: false, newHashes: ["x"]), at: rig.clock.now)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id, proof: otherContent), client: client)
                == [.error(PresenceGate.Refusal.invalid.message)])
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id, proof: undoProof), client: client)
                == [.error(PresenceGate.Refusal.invalid.message)])
            #expect(rig.doctor.snapshot() == before)
            let proof = try laptop.proof(.configChange(messageId: id, undo: false, newHashes: hashes), at: rig.clock.now)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id, proof: proof), client: client)
                == [.configChangeState(messageId: id, state: .applied)])
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id), client: client) == [.error(PresenceGate.Refusal.missing.message)])
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id, proof: undoProof), client: client)
                == [.configChangeState(messageId: id, state: .undone)])
        }
    }

    @Test func theClickChecksAgainWhatTheProposalChecked() async throws {
        try await Rig.with { rig in
            let id = try rig.store(try await rig.propose(F.threeFiles()))
            try Data("# Agents, written meanwhile\n".utf8).write(to: rig.doctor.agentsMd)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id))
                == [.error("Not done: ~/code/demo/AGENTS.md changed since the card was drawn. The file changed; ask again.")])
            try FileManager.default.removeItem(at: rig.doctor.agentsMd)
            try Data(" ".utf8).write(to: rig.doctor.claudeMd)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id))
                == [.error("Not done: ~/code/demo/CLAUDE.md changed since the card was drawn. The file changed; ask again.")])
        }
    }

    /// A stored change the policy would refuse (as if the store were tampered with) is refused
    /// at the click, even with hashes that match.
    @Test func aStoredChangeThePolicyRefusesIsNeverWritten() async throws {
        try await Rig.with { rig in
            let old = try #require(F.read(rig.doctor.settings))
            let new = old.replacingOccurrences(of: "\"model\": \"opus\"", with: "\"model\": \"haiku\"")
            let file = ConfigFileChange(
                target: "claude-user-settings", displayPath: "~/.claude/settings.json", isNew: false, executable: false,
                diff: UnifiedDiff.make(old: old, new: new, path: "~/.claude/settings.json"), baseSHA256: F.sha(old), newSHA256: F.sha(new))
            let folder = ConfigBackups.name(for: UUID(), at: rig.clock.now)
            let id = try rig.store(.configChange(files: [file], backupFolder: folder, projectPath: nil))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id))
                == [.error("Not done: " + ConfigChangePolicy.Refusal.protectedKey("model").text)])
            let unknownTarget = ConfigFileChange(
                target: "codex-hooks", displayPath: "~/.codex/hooks.json", isNew: false, executable: false, diff: "",
                baseSHA256: nil, newSHA256: "")
            let other = try rig.store(.configChange(files: [unknownTarget], backupFolder: folder, projectPath: nil))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: other))
                == [.error("Not done: " + ConfigChangePolicy.Refusal.notAllowed("~/.codex/hooks.json").text)])
            let wrongHash = ConfigFileChange(
                target: file.target, displayPath: file.displayPath, isNew: false, executable: false, diff: file.diff,
                baseSHA256: file.baseSHA256, newSHA256: F.sha("other"))
            let third = try rig.store(.configChange(files: [wrongHash], backupFolder: folder, projectPath: nil))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: third))
                == [.error("Not done: ~/.claude/settings.json changed since the card was drawn. The file changed; ask again.")])
            let moved = ConfigFileChange(
                target: file.target, displayPath: "~/elsewhere.json", isNew: false, executable: false, diff: file.diff,
                baseSHA256: file.baseSHA256, newSHA256: file.newSHA256)
            let fourth = try rig.store(.configChange(files: [moved], backupFolder: folder, projectPath: nil))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: fourth))
                == [.error("Not done: ~/elsewhere.json changed since the card was drawn. The file changed; ask again.")])
            #expect(F.read(rig.doctor.settings) == old)
        }
    }

    @Test func whenTheBackupOrAWriteFailsNothingIsChanged() async throws {
        try await Rig.with { rig in
            let id = try rig.store(try await rig.propose(F.threeFiles()))
            let old = try #require(F.read(rig.doctor.settings))
            let root = rig.paths.root.appendingPathComponent(ConfigBackups.folderName)
            try Data().write(to: root)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.error(HostEngine.configChangeBackupFailed)])
            try FileManager.default.removeItem(at: root)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: rig.doctor.project.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.doctor.project.path) }
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id))
                == [.error("Not done: ~/code/demo/AGENTS.md could not be written. Every file is as it was.")])
            #expect(F.read(rig.doctor.settings) == old)
        }
    }

    @Test func undoIsAllOrNoneAndSaysWhereTheBackupIs() async throws {
        try await Rig.with { rig in
            let id = try rig.store(try await rig.propose(F.threeFiles()))
            _ = await rig.engine.handle(.applyConfigChange(messageId: id))
            let applied = try #require(F.read(rig.doctor.settings))
            try Data("# edited\n".utf8).write(to: rig.doctor.claudeMd)
            let replies = await rig.engine.handle(.undoConfigChange(messageId: id))
            guard case .error(let text)? = replies.first, replies.count == 1 else {
                Issue.record("expected one refusal, got \(replies)")
                return
            }
            #expect(text.hasPrefix("Not undone: ~/code/demo/CLAUDE.md changed since the change was applied, so nothing was restored. "
                + "Restore by hand from the backup (config-backups/"))
            #expect(F.read(rig.doctor.settings) == applied)
        }
    }

    @Test func aChangeOlderThanItsBackupIsNeitherAppliedNorUndone() async throws {
        try await Rig.with { rig in
            let action = try await rig.propose(F.threeFiles())
            guard case .configChange(let files, _, let project) = action else { return }
            let old = ConfigBackups.name(for: UUID(), at: rig.clock.now.addingTimeInterval(-ConfigBackups.keptFor - 60))
            let id = try rig.store(.configChange(files: files, backupFolder: old, projectPath: project))
            let expired: [ServerMessage] = [.configChangeState(messageId: id, state: .expired), .error(HostEngine.configChangeExpired)]
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == expired)
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id)) == expired)
            #expect(await rig.engine.handle(.openSupervisor, client: ClientOutbox()).last == .configChangeState(messageId: id, state: .expired))
        }
    }

    @Test func undoFailuresAreSaid() async throws {
        try await Rig.with { rig in
            let action = try await rig.propose(F.threeFiles())
            guard case .configChange(_, let name, _) = action else { return }
            let id = try rig.store(action)
            _ = await rig.engine.handle(.applyConfigChange(messageId: id))
            let folder = rig.paths.root.appendingPathComponent(ConfigBackups.folderName).appendingPathComponent(name)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("0-settings.json"))
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id)) == [.error("Not undone: the backup could not be read or recorded.")])
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: rig.doctor.project.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.doctor.project.path) }
            try Data(try #require(F.read(rig.doctor.settings)).utf8).write(to: folder.appendingPathComponent("0-settings.json"))
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id))
                == [.error("Not undone: ~/code/demo/AGENTS.md could not be written back. Every file is as it was.")])
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.doctor.project.path)
            try FileManager.default.removeItem(at: rig.doctor.settings)
            try FileManager.default.createSymbolicLink(atPath: rig.doctor.settings.path, withDestinationPath: "/etc/hosts")
            #expect(await rig.engine.handle(.undoConfigChange(messageId: id))
                == [.error("Not undone: " + ConfigChangePolicy.Refusal.notAllowed("~/.claude/settings.json").text)])
        }
    }

    @Test func theHomeAndTheProjectMustStillBeThere() async throws {
        try await Rig.with(home: nil) { rig in
            let id = try rig.store(try await rig.propose(F.threeFiles()))
            try FileManager.default.removeItem(at: rig.doctor.project)
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.error(HostEngine.configChangeNoProject)])
        }
        try await Rig.with(listsProject: false) { rig in
            let id = try rig.store(try await rig.propose(F.threeFiles()))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.error(HostEngine.configChangeNoProject)])
        }
        try await Rig.with(home: "/nonexistent-octopod-home") { rig in
            let id = try rig.store(try await rig.propose(F.request(F.file("claude-user-settings", edits: [F.disable("b")]))))
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.error(HostEngine.configChangeNoHome)])
        }
    }

    @Test func anEngineWithoutAHomeOrAStoreThatFailsChangesNothing() async throws {
        try await Rig.with { rig in
            let id = try rig.store(try await rig.propose(F.threeFiles()))
            let homeless = HostEngine(
                store: rig.store, rules: RuleEngine(home: HostEngine.noHome),
                tmux: TmuxController(runner: ScriptedRunner(), tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
                notifier: nil, paths: rig.paths, config: HostConfig(projectRoots: [], ntfy: NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "t", enabled: false), claudePath: "/c", tmuxPath: "/t"),
                hookBinary: URL(fileURLWithPath: "/opt/mc/bin/mc-hook"), clock: { Date() }, supervisor: rig.supervisor,
                gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: rig.paths.root), review: ChangeReview.none, agentEnvironment: { [:] })
            #expect(await homeless.handle(.applyConfigChange(messageId: id)) == [.error(HostEngine.configChangeNoHome)])
            try rig.store.withDatabase { try $0.execute("DROP TABLE supervisor_message_actions") }
            #expect(await rig.engine.handle(.applyConfigChange(messageId: id)) == [.error(HostErrorText.storeFailure)])
        }
    }
}
