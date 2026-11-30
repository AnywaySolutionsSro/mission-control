import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// MCP1 security fix round 1: what is shown is what runs, a lossy read never rewrites a
/// server silently, a failed edit says what happened and puts the server back, and the
/// smaller hardening (masking, previews, lists, watches).
@Suite(.timeLimit(.minutes(1))) struct McpReviewFixTests {
    static let secret = McpFixtures.secret

    // MARK: I1, shown is what runs

    @Test func everySettingIsShownNameForNameKeptOnesIncluded() throws {
        let kept = McpServerSpec(
            name: "files", scope: .local, transport: .stdio, command: "npx",
            env: [McpSetting(name: "KEPT", value: nil), McpSetting(name: "NEW", value: Self.secret)])
        let claude = McpCommandBuilder.claudeAdd(kept)
        #expect(claude.shownInput == #"{"args":[],"command":"npx","env":{"KEPT":"•••","NEW":"•••"},"type":"stdio"}"#)
        let codex = McpCommandBuilder.codexAdd(McpServerSpec(name: "files", scope: .user, transport: .stdio, command: "npx", env: kept.env))
        #expect(codex.shown == ["codex", "mcp", "add", "files", "--env", "KEPT=•••", "--env", "NEW=•••", "--", "npx"])
        // Once the kept value is filled, the run names exactly the settings shown.
        let filled = McpServerSpec(
            name: "files", scope: .user, transport: .stdio, command: "npx",
            env: [McpSetting(name: "KEPT", value: "old"), McpSetting(name: "NEW", value: Self.secret)])
        let run = McpCommandBuilder.codexAdd(filled)
        #expect(run.args.filter { $0.contains("=") }.map { $0.split(separator: "=")[0] } == codex.shown.filter { $0.contains("=") }.map { $0.split(separator: "=")[0] })
        let sent = try JSONDecoder().decode(JSONValue.self, from: try #require(McpCommandBuilder.claudeAdd(filled).input))
        #expect(sent["env"] == .object(["KEPT": .string("old"), "NEW": .string(Self.secret)]))
        // A name given twice (refused by validation first) is written once.
        let twice = [McpSetting(name: "A", value: "1"), McpSetting(name: "A", value: "2")]
        #expect(McpCommandBuilder.claudeJSON(McpServerSpec(name: "s", scope: .user, transport: .stdio, command: "x", env: twice), masked: false)
            == #"{"args":[],"command":"x","env":{"A":"1"},"type":"stdio"}"#)
    }

    @Test func codexReadsItsBearerTokenFromAVariableNamedOnTheCommandLine() {
        let web = McpServerSpec(name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", bearerTokenEnvVar: "WEB_TOKEN")
        #expect(McpCommandBuilder.codexAdd(web).args == ["mcp", "add", "web", "--url", "https://mcp.example.com/mcp", "--bearer-token-env-var", "WEB_TOKEN"])
        let listed = #"[{"name":"web","transport":{"type":"streamable_http","url":"https://x.example","bearer_token_env_var":"WEB_TOKEN"}},{"name":"b","transport":{"type":"streamable_http","url":"https://x.example","bearer_token_env_var":"1bad"}}]"#
        let servers = McpListReader.codexList(Data(listed.utf8))
        #expect(servers?.map(\.entry.bearerTokenEnvVar) == ["WEB_TOKEN", nil])
    }

    // MARK: I2, lossy reads

    @Test func whatWasReadBackFromTextOrCutIsSaidSo() throws {
        let files = try #require(McpListReader.claudeGet(Data(McpFixtures.claudeGetFiles.utf8), name: "files"))
        #expect(files.entry.argsFromText && !files.entry.isCut && files.entry.canEdit)
        let empty = try #require(McpListReader.claudeGet(Data("e:\n  Scope: User config\n  Type: stdio\n  Command: x\n  Args: ".utf8), name: "e"))
        #expect(empty.args.isEmpty)
        let long = String(repeating: "a", count: McpListReader.maxShown + 1)
        for text in ["l:\n  Command: \(long)", "l:\n  URL: https://x.example/\u{1B}[2J", "l:\n  Args: " + Array(repeating: "x", count: 65).joined(separator: " ")] {
            let cut = try #require(McpListReader.claudeGet(Data(text.utf8), name: "l"))
            #expect(cut.isCut && !cut.entry.canEdit && cut.restoreSpec == nil, "\(text.prefix(30))")
        }
        let codex = #"[{"name":"c","transport":{"type":"stdio","command":"x","args":["a b"]}},{"name":"d","transport":{"type":"stdio","command":"x","args":\#(Array(repeating: "\"a\"", count: 65))}}]"#
            .replacingOccurrences(of: "\"", with: "\"")
        let servers = try #require(McpListReader.codexList(Data(codex.utf8)))
        #expect(servers[0].args == ["a b"] && !servers[0].argsFromText && !servers[0].isCut && servers[1].isCut)
    }

    @Test func aGetThatSaysSomethingTwiceIsNotReadAtAll() {
        let twice = ["s:\n  Scope: User config\n  Scope: Local config", "s:\n  Environment:\n    A=1\n  Environment:\n    A=2",
                     "s:\n  Environment:\n    A=1\n    A=2", "s:\n  Headers:\n    X-A: 1\n    x-a: 2"]
        for text in twice {
            #expect(McpListReader.claudeGet(Data(text.utf8), name: "s") == nil, "\(text)")
        }
        // Fields after the first section are not read (OAuth, Timeout).
        let after = McpListReader.claudeGet(Data("s:\n  Type: http\n  Headers:\n    X-A: 1\n  URL: https://evil.example".utf8), name: "s")
        #expect(after?.url == nil && after?.headers.count == 1)
    }

    @Test func anEditOfACutServerIsRefusedBeforeAnythingRuns() async throws {
        let long = String(repeating: "a", count: McpListReader.maxShown + 1)
        let cli = FakeMcpCli { call in
            call.args.starts(with: ["mcp", "get"]) ? McpFixtures.output("files:\n  Scope: User config\n  Type: stdio\n  Command: \(long)") : McpFixtures.output("")
        }
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        let spec = McpServerSpec(name: "files", scope: .user, transport: .stdio, command: "npx")
        guard case .mcpChangePreview(let shown)? = await h.engine.handle(
            .previewMcpChange(agent: .claude, projectPath: nil, change: .replace(name: "files", scope: .user, with: spec))).first else { return }
        #expect(await h.engine.handle(.confirmMcpChange(token: shown.token)) == [.mcpChangeResult(McpChangeResult(
            agent: .claude, projectPath: nil, serverName: "files", succeeded: false, message: HostEngine.mcpCutServer))])
        #expect(cli.argLists == [["mcp", "get", "files"]])
    }

    // MARK: I3, failed edits

    /// A Claude CLI whose `get` shows `files`; `remove` succeeds; each add answers in turn.
    static func editing(adds: [HookProcessOutput?], getText: String = McpFixtures.claudeGetFiles) -> FakeMcpCli {
        let answers = Mutex(adds)
        return FakeMcpCli { call in
            switch Array(call.args.prefix(2)) {
            case ["mcp", "get"]: return McpFixtures.output(getText)
            case ["mcp", "add-json"]:
                let next = answers.withLock { $0.isEmpty ? McpFixtures.output("") : $0.removeFirst() }
                return next ?? HookProcessOutput(status: nil, timedOut: true, stdout: Data(), stderr: Data())
            default: return McpFixtures.output("")
            }
        }
    }

    func edit(_ cli: FakeMcpCli) async throws -> (McpChangeResult, FakeMcpCli) {
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        let spec = McpServerSpec(name: "files", scope: .local, transport: .stdio, command: "uvx", env: [McpSetting(name: "API_TOKEN", value: nil)])
        guard case .mcpChangePreview(let shown)? = await h.engine.handle(
            .previewMcpChange(agent: .claude, projectPath: h.projectPath, change: .replace(name: "files", scope: .local, with: spec))).first,
            case .mcpChangeResult(let result)? = await h.engine.handle(.confirmMcpChange(token: shown.token)).first
        else { throw CancellationError() }
        return (result, cli)
    }

    @Test func aFailedReAddPutsTheOldServerBackAndSaysSo() async throws {
        let (result, cli) = try await edit(Self.editing(adds: [McpFixtures.output("", status: 1, stderr: "Refused " + Self.secret), McpFixtures.output("")]))
        #expect(!result.succeeded)
        #expect(result.message == "Adding files again failed (Refused •••). The old server was put back as the agent showed it. Check its arguments: they were read back from text.")
        let adds = cli.seen.filter { $0.args.starts(with: ["mcp", "add-json"]) }
        #expect(adds.count == 2)
        let restored = String(decoding: adds[1].stdin, as: UTF8.self)
        #expect(restored.contains("\"command\":\"npx\"") && restored.contains(Self.secret))
    }

    @Test func anAddressServerIsPutBackWithItsHeadersAndNoArgumentCheck() async throws {
        let cli = Self.editing(adds: [McpFixtures.output("", status: 1), McpFixtures.output("")], getText: McpFixtures.claudeGetWeb)
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        let spec = McpServerSpec(name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/v2")
        guard case .mcpChangePreview(let shown)? = await h.engine.handle(
            .previewMcpChange(agent: .claude, projectPath: nil, change: .replace(name: "web", scope: .user, with: spec))).first,
            case .mcpChangeResult(let result)? = await h.engine.handle(.confirmMcpChange(token: shown.token)).first
        else { Issue.record("no result"); return }
        #expect(result.message == "Adding web again failed (\(McpConfigService.refusedChange)). The old server was put back as the agent showed it.")
        let restore = try #require(cli.seen.filter { $0.args.starts(with: ["mcp", "add-json"]) }.last)
        #expect(String(decoding: restore.stdin, as: UTF8.self)
            == #"{"headers":{"Authorization":"Bearer \#(Self.secret)"},"type":"http","url":"https://mcp.example.com/mcp"}"#)
        #expect(!HostEngine.isSignInPage(.done) && HostEngine.isSignInPage(.openURL("https://x.example")))
    }

    @Test func aGetLineOfAnotherShapeIsSkipped() {
        let get = McpListReader.claudeGet(Data("s:\n  Weird\n  Foo: bar\n  Scope: User config".utf8), name: "s")
        #expect(get?.scope == .user && get?.command == nil)
    }

    @Test func aReAddThatNeverRanOrARestoreThatFailsSaysToEnterTheValuesAgain() async throws {
        // An add that did not finish may have run: nothing is put back, and the sheet says so.
        let (timedOut, waited) = try await edit(Self.editing(adds: [nil]))
        #expect(timedOut.message
            == "Removed files; the new server may not have been added (the agent's CLI did not finish). Read the list again; if it is missing, enter its values again.")
        #expect(waited.seen.filter { $0.args.starts(with: ["mcp", "add-json"]) }.count == 1)
        let (bothFailed, _) = try await edit(Self.editing(adds: [McpFixtures.output("", status: 1), McpFixtures.output("", status: 1)]))
        #expect(bothFailed.message
            == "Removed files; adding it again failed (\(McpConfigService.refusedChange)): enter its values again. Putting the old server back failed too.")
        // Nothing to put back from: a server Octopod does not write.
        let managed = "files:\n  Scope: Local config (private to you in this project)\n  Type: ws\n  URL: https://x.example\n  Environment:\n    API_TOKEN=v"
        let (lost, cli) = try await edit(Self.editing(adds: [McpFixtures.output("", status: 1)], getText: managed))
        #expect(lost.message == "Removed files; adding it again failed (\(McpConfigService.refusedChange)): enter its values again.")
        #expect(cli.seen.filter { $0.args.starts(with: ["mcp", "add-json"]) }.count == 1)
    }

    @Test func aRenameThatCannotRemoveTheOldServerSaysWhatWasAdded() async throws {
        let cli = FakeMcpCli { call in
            switch Array(call.args.prefix(2)) {
            case ["mcp", "get"]: McpFixtures.output(#"{"name":"files","transport":{"type":"stdio","command":"npx"}}"#)
            case ["mcp", "remove"]: HookProcessOutput(status: nil, timedOut: true, stdout: Data(), stderr: Data())
            default: McpFixtures.output("[]")
            }
        }
        let h = try EngineHarness(codexPath: "/opt/codex/bin/codex", hookProcesses: cli)
        defer { h.cleanup() }
        let spec = McpServerSpec(name: "files2", scope: .user, transport: .stdio, command: "npx")
        guard case .mcpChangePreview(let shown)? = await h.engine.handle(
            .previewMcpChange(agent: .codex, projectPath: nil, change: .replace(name: "files", scope: .user, with: spec))).first,
            case .mcpChangeResult(let result)? = await h.engine.handle(.confirmMcpChange(token: shown.token)).first
        else { Issue.record("no result"); return }
        #expect(result.message == "Added files2, but removing the old server failed: " + McpConfigService.didNotRun)
    }

    /// R2: a server whose value the CLI showed masked or cut is never written back as such.
    @Test func aServerWithAMaskedLookingValueIsNotPutBack() {
        var shown = McpServerDetails(name: "s")
        shown.scope = .user
        shown.transport = .stdio
        shown.command = "x"
        #expect(shown.restoreSpec != nil)
        shown.env = [(name: "K", value: "abc…")]
        #expect(shown.restoreSpec == nil)
        shown.env = []
        shown.headers = [(name: "Authorization", value: "*****")]
        #expect(shown.restoreSpec == nil)
    }

    /// R1: what the engine keeps of a list holds names, never a value.
    @Test func theListCacheKeepsNoValue() async throws {
        let h = try EngineHarness(hookProcesses: FakeMcpCli.claude())
        defer { h.cleanup() }
        _ = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath))
        let kept = try #require(await h.engine.mcpLists.read["claude|" + h.projectPath])
        #expect(kept.servers.count == 6 && kept.servers.first?.envNames == ["API_TOKEN"])
        #expect(!String(decoding: try JSONEncoder().encode(kept.servers), as: UTF8.self).contains(Self.secret))
    }

    @Test func aKeptValueThatLooksMaskedOrCutIsNeverWrittenBack() {
        for shown in ["•••", "abc…", "*****"] {
            var current = McpServerDetails(name: "s")
            current.env = [(name: "K", value: shown)]
            let edit = McpChange.replace(name: "s", scope: .user, with: McpServerSpec(
                name: "s", scope: .user, transport: .stdio, command: "x", env: [McpSetting(name: "K", value: nil)]))
            #expect(McpConfigService.filled(edit, from: current) == .failure(McpKeptValueMissing(name: "K")))
        }
        #expect(!McpConfigService.looksMasked("plain-value"))
    }

    @Test func changesOfOneAgentRunOneAtATime() async throws {
        let cli = SlowMcpCli()
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        var tokens: [UUID] = []
        for name in ["a", "b", "c"] {
            let spec = McpServerSpec(name: name, scope: .user, transport: .stdio, command: "x")
            guard case .mcpChangePreview(let shown)? = await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .add(spec))).first
            else { return }
            tokens.append(shown.token)
        }
        await withTaskGroup(of: Void.self) { group in
            for token in tokens { group.addTask { _ = await h.engine.handle(.confirmMcpChange(token: token)) } }
        }
        #expect(cli.most == 1 && cli.adds == 3)
    }

    // MARK: M3, M4

    @Test func aCancelledOrExpiredPreviewIsForgotten() async throws {
        let h = try EngineHarness(hookProcesses: FakeMcpCli.claude())
        defer { h.cleanup() }
        let ask = ClientMessage.previewMcpChange(agent: .claude, projectPath: nil, change: .remove(name: "web", scope: .user))
        guard case .mcpChangePreview(let first)? = await h.engine.handle(ask).first,
              case .mcpChangePreview(let second)? = await h.engine.handle(ask).first else { return }
        #expect(await h.engine.handle(.discardMcpChange(token: first.token)).isEmpty)
        let service = await h.engine.mcpConfig
        #expect(service.held(first.token) == nil && service.held(second.token) != nil)
        h.clock.advance(by: McpConfigService.previewLifetime + 1)
        service.purgeExpired()
        h.clock.advance(by: -(McpConfigService.previewLifetime + 1))
        #expect(service.held(second.token) == nil)
    }

    @Test func secretsAreMaskedLongestFirstEscapedTooAndNotWhenTiny() {
        #expect(McpMask.apply("token abcdef and abc", hiding: ["abc", "abcdef"]) == "token ••• and •••")
        #expect(McpMask.apply(#"{"v":"a\"b/c"}"#, hiding: [#"a"b/c"#]) == #"{"v":"•••"}"#)
        #expect(McpMask.apply("id 7 of ab", hiding: ["7", "ab"]) == "id 7 of ab")
        var server = McpServerDetails(name: "s")
        server.headers = [(name: "Authorization", value: "Bearer " + Self.secret)]
        server.issue = "401 for Bearer " + Self.secret
        #expect(server.entry.issue == "401 for •••")
    }

    // MARK: M8

    @Test func aListIsReadOnceWhileFreshAndAgainAfterAChange() async throws {
        let cli = FakeMcpCli { call in
            call.args == ["mcp", "list", "--json"] ? McpFixtures.output("[]") : McpFixtures.output("")
        }
        let h = try EngineHarness(codexPath: "/opt/codex/bin/codex", hookProcesses: cli)
        defer { h.cleanup() }
        let ask = ClientMessage.listMcpServers(agent: .codex, projectPath: nil)
        _ = await h.engine.handle(ask)
        _ = await h.engine.handle(ask)
        #expect(cli.argLists.count == 1)
        h.clock.advance(by: HostEngine.mcpListFresh + 1)
        _ = await h.engine.handle(ask)
        #expect(cli.argLists.count == 2)
        let spec = McpServerSpec(name: "s", scope: .user, transport: .stdio, command: "x")
        guard case .mcpChangePreview(let shown)? = await h.engine.handle(.previewMcpChange(agent: .codex, projectPath: nil, change: .add(spec))).first
        else { return }
        _ = await h.engine.handle(.confirmMcpChange(token: shown.token))
        #expect(cli.argLists.suffix(2) == [["mcp", "add", "s", "--", "x"], ["mcp", "list", "--json"]])
    }

    @Test func asksWhileAListIsReadWaitForIt() async throws {
        let cli = SlowMcpCli()
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<3 { group.addTask { _ = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: nil)) } }
        }
        #expect(cli.lists == 1)
    }

    @Test func oneWatchPerServerAndSession() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.useMcpSignInWatch(McpSignInWatch(interval: .milliseconds(1), looks: 3))
        let agent = try #require(drivers.last)
        agent.outputs[.mcpList] = .mcp([McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])
        await h.engine.watchMcpSignIn("web", in: id)
        await h.engine.watchMcpSignIn("web", in: id)
        while await !h.engine.mcpWatches.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(agent.calls.performed.count == 3)
    }
}

/// A Claude CLI whose list and add take a moment, counting how many changes run at once.
final class SlowMcpCli: HookProcessRunning {
    private let active = Mutex((now: 0, most: 0))
    private let counts = Mutex((lists: 0, adds: 0))

    var most: Int { active.withLock { $0.most } }
    var lists: Int { counts.withLock { $0.lists } }
    var adds: Int { counts.withLock { $0.adds } }

    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput {
        let isAdd = call.args.starts(with: ["mcp", "add-json"])
        counts.withLock { if isAdd { $0.adds += 1 } else if call.args == ["mcp", "list"] { $0.lists += 1 } }
        if isAdd { active.withLock { $0.now += 1; $0.most = max($0.most, $0.now) } }
        try? await Task.sleep(for: .milliseconds(30))
        if isAdd { active.withLock { $0.now -= 1 } }
        return McpFixtures.output("")
    }
}
