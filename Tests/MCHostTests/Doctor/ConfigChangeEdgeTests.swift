import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The edges of a doctor's config change: writes that fail part way, files that changed or
/// moved since the proposal, text the line scanners cannot read, and the writer's guard.
@Suite struct ConfigChangeEdgeTests {
    typealias F = ConfigChangeFixtures
    typealias Refusal = ConfigChangePolicy.Refusal
    static let id = UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000003")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Backups and the writer

    @Test func aBackupThatCannotBeWrittenWhollyIsRefused() throws {
        try DoctorHome.with { home in
            let folder = home.backups.folder(for: Self.id, at: Self.at)
            try home.backups.create(folder)
            #expect(throws: ConfigBackups.Failure.notWritten) {
                try home.backups.write(Data("{}".utf8), named: "0-settings.json", in: folder, writeAll: { _, _ in false })
            }
        }
    }

    @Test func onlyATestProcessGuardsAHome() {
        #expect(ConfigWriter.testProcessHome(name: "Octopod", bundles: ["/Applications/Octopod.app"]) == nil)
        #expect(ConfigWriter.testProcessHome(name: "xctest", bundles: []) == ConfigWriter.accountHome())
    }

    @Test func aWriterWithNoGuardWritesWhereItIsPointed() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.request(F.file("agents-md", content: "# Agents\n")))
            let folder = home.backups.folder(for: Self.id, at: Self.at)
            try ConfigWriter(guardedHome: nil).apply(plan, backups: home.backups, folder: folder, messageId: Self.id, at: Self.at)
            #expect(F.read(home.agentsMd) == "# Agents\n")
        }
    }

    @Test func aSweepOfAFolderThatIsGoneRemovesNothing() throws {
        try DoctorHome.with { home in
            let gone = home.base.appendingPathComponent("gone/settings.json").path
            let wire = ConfigFileChange(
                target: "claude-user-settings", displayPath: "x", isNew: true, executable: false, diff: "", baseSHA256: nil,
                newSHA256: F.sha("{}"))
            ConfigWriter.sweep([PlannedChange(path: gone, old: nil, new: Data("{}".utf8), mode: 0o644, wire: wire)])
            #expect(!FileManager.default.fileExists(atPath: home.base.appendingPathComponent("gone").path))
        }
    }

    @Test func anEmptyFileReadsAsNoBytesAndAWriteThatCannotGoOnSaysSo() throws {
        try DoctorHome.with { home in
            try home.write("empty.json", "")
            let path = home.home.appendingPathComponent("empty.json").path
            #expect(ConfigWriter.readRegular(path, maxBytes: 16)?.data == Data())
            let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC)
            defer { close(descriptor) }
            #expect(descriptor >= 0)
            #expect(!ConfigWriter.writeAll(Data("x".utf8), to: descriptor))
            #expect(ConfigWriter.writeAll(Data(), to: descriptor))
        }
    }

    // MARK: Targets and replays

    @Test func eachConfigFileIsCheckedAsItsOwnReadTarget() {
        let targets = WritableTarget.allCases.map(\.configTarget)
        #expect(targets == [.claudeUserSettings, .codexConfig, .claudeProjectSettings, .claudeProjectLocalSettings, .projectMcp, nil, nil])
    }

    @Test func aReplayRefusesAFileThatChangedSinceTheProposal() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.request(F.file("claude-user-settings", edits: [F.disable("tracker")])))
            let old = try #require(F.read(home.settings))
            try home.write(".claude/settings.json", old + " ")
            #expect(throws: ConfigChangeReplay.Failure.changed("~/.claude/settings.json")) {
                try ConfigChangeReplay.changes([plan[0].wire], roots: home.roots)
            }
        }
    }

    @Test func aReplayedNewFileMarkedExecutableIsWrittenSevenFiftyFive() throws {
        try DoctorHome.with { home in
            let wire = try home.build(F.request(F.file("agents-md", content: "x\n")))[0].wire
            let executable = ConfigFileChange(
                target: wire.target, displayPath: wire.displayPath, isNew: true, executable: true, diff: wire.diff, baseSHA256: nil,
                newSHA256: wire.newSHA256)
            let replayed = try ConfigChangeReplay.changes([executable], roots: home.roots)
            #expect(replayed.map(\.mode) == [0o755])
        }
    }

    // MARK: Building

    @Test func aNewCodexConfigIsMadeFromContent() throws {
        try DoctorHome.with { home in
            try FileManager.default.removeItem(at: home.home.appendingPathComponent(".codex/config.toml"))
            let plan = try home.build(F.request(F.file("codex-config", content: "[features]\nx = true\n")))
            #expect(plan.map(\.wire.isNew) == [true] && plan[0].old == nil)
        }
    }

    @Test func anEditThatGrowsTheFilePastItsLimitIsRefused() throws {
        try DoctorHome.with { home in
            let head = #"{"model": "x", "pad": ""#
            let pad = String(repeating: "a", count: ConfigChangePolicy.maxBytes - 8 - head.utf8.count)
            try home.write(".claude/settings.json", head + pad + "\"}\n")
            #expect(throws: Refusal.tooLarge) {
                _ = try home.build(F.request(F.file("claude-user-settings", edits: [F.edit(#""x""#, #""xxxxxxxxxxxxxxxxxxxx""#)])))
            }
        }
    }

    @Test func aNewFileWhoseRealPathWouldBeTooLongIsRefused() throws {
        try DoctorHome.with { home in
            // The project's `.claude` is a link to a folder deep enough that the file in it
            // would pass the longest path the doctor opens.
            var deep = home.project
            while deep.path.utf8.count < AgentConfigRoots.maxPathBytes - 12 {
                let room = AgentConfigRoots.maxPathBytes - 12 - deep.path.utf8.count
                deep.appendPathComponent(String(repeating: "d", count: max(1, min(200, room - 1))))
            }
            try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
            let link = home.project.appendingPathComponent(".claude")
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: deep.path)
            #expect(throws: Refusal.sensitive) {
                _ = try home.build(F.request(F.file("claude-project-local-settings", content: "{}\n")))
            }
        }
    }

    @Test func aProblemTheFileHadTwiceIsNewOnlyAtItsThirdTime() {
        let problem = "line 3 is not a table, a key or a comment"
        #expect(ConfigChangePolicy.introducedProblems([problem, problem], [problem, problem]) == [])
        #expect(ConfigChangePolicy.introducedProblems([problem, problem], [problem, problem, problem]) == [problem])
    }

    // MARK: JSON lines

    @Test func jsonLinePathsReadWordsLooseCommasAndBadEscapes() {
        #expect(JsonLinePaths.paths("[12, true]") == [[["0"], ["1"]]])
        #expect(JsonLinePaths.paths("1,2") == [[[], []]])
        #expect(JsonLinePaths.paths(#"{"a\q": 1}"#) == [[[#""a\q""#], [#""a\q""#]]])
    }

    @Test func aKeyBelowASecretNameNeverChangesAndATextFilesLinesAreRedacted() {
        #expect(!ConfigChangeLines.isEditable([], .projectMcp))
        #expect(!ConfigChangeLines.isEditable(["mcpServers", "search", "api_key"], .projectMcp))
        #expect(ConfigChangeLines.isEditable(["mcpServers", "search", "disabled"], .projectMcp))
        let shown = ConfigChangeLines.shown(.agentsMd, old: "")(0, "key sk-ant-FAKE0123456789abcdefghij\nnext")
        expectNoSecret(shown)
        #expect(!shown.contains("\n"))
    }

    // MARK: TOML lines

    @Test func tomlLinesNameTheirPathAndShowOnlyWhatIsEditable() {
        #expect([TomlLines.Kind.blank, .comment, .unknown].map(\.path) == [nil, nil, nil])
        #expect(TomlLines.Kind.table(["features"]).shown("[features]") == "[features]")
        #expect(TomlLines.Kind.pair(path: ["features", "x"], key: ["x"]).shown("  x = true") == "  x = true")
        #expect(TomlLines.Kind.comment.shown("  # FAKECOMMENT") == "  # " + ConfigRedactor.redacted)
        let lines = TomlLines("x = 1\njunk\n\u{0B}\nnotes = \"\"\"\nFAKE inside\n\"\"\"\n")
        #expect(lines.kind(1) == .unknown)
        #expect(lines.kind(2) == .unknown)
        #expect(lines.kind(4) == .continuation(opener: ["notes"]))
    }

    @Test func aLineThatCannotBeReadIsAProtectedKeyEvenWithoutTheValidityCheck() {
        let old = "[features]\nx = true\n"
        #expect(throws: Refusal.protectedKey("?")) { try ConfigChangeToml.check(old: old, new: old + "[a b]\ny = true\n") }
    }

    @Test func aSwitchSaidTwiceInTheFileIsReadByItsLastValue() throws {
        // Removing the later `true` leaves the server off: allowed.
        try ConfigChangeToml.check(
            old: "[mcp_servers.a]\nenabled = false\nenabled = true\n", new: "[mcp_servers.a]\nenabled = false\n")
        // Removing the later `false` would turn it on: refused.
        #expect(throws: Refusal.protectedKey("mcp_servers.a.enabled")) {
            try ConfigChangeToml.check(
                old: "[mcp_servers.a]\nenabled = true\nenabled = false\n", new: "[mcp_servers.a]\nenabled = true\n")
        }
    }

    // MARK: Hook processes

    @Test func aGroupIsNeverSignalledOnceItsLeaderExited() {
        // An id no process can have: even a wrong signal would reach nothing.
        let killer = GroupKiller(pid: 99_999_999)
        killer.finish(killing: false)
        killer.kill(timedOut: true)
        #expect(!killer.timedOut)
    }
}
