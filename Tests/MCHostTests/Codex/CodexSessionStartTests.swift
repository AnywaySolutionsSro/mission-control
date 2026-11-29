import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// `CodexSession.start()`: the handshake's order, its gates (version, account, trust) and
/// what a started session announces.
@Suite(.timeLimit(.minutes(2))) struct CodexSessionStartTests {
    typealias H = CodexHarness

    // MARK: Order

    /// The brief's order holds as written for a folder that is not trusted. In a trusted one
    /// `config/read` comes before the thread is loaded: Codex itself must confirm the trust.
    @Test func theHandshakeOrderIsFixed() async throws {
        let untrusted = try await H.started(folderTrusted: false)
        #expect(untrusted.methods.prefix(4) == ["initialize", "initialized", "account/read", "thread/start"])
        #expect(untrusted.written[0]["params"]?["capabilities"]?["experimentalApi"] == true)
        #expect(untrusted.written[0]["params"]?["clientInfo"]?["name"] == "octopod")
        #expect(untrusted.methods == [
            "initialize", "initialized", "account/read", "thread/start", "account/rateLimits/read", "model/list",
            "collaborationMode/list", "skills/list",
        ])
        let trusted = try await H.started()
        #expect(trusted.methods == [
            "initialize", "initialized", "account/read", "config/read", "thread/start", "account/rateLimits/read", "model/list",
            "collaborationMode/list", "skills/list",
        ])
        #expect(trusted.transport.inner.unmetExpectations.isEmpty)
        #expect(untrusted.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func everyRequestHasItsOwnNumberAndOnlyRequestsHaveOne() async throws {
        let harness = try await H.started()
        let ids = harness.written.compactMap { $0["id"] }
        #expect(ids == (1...8).map { JSONValue.number(Double($0)) })
        #expect(harness.written[1] == ["method": "initialized"])
    }

    @Test func aStartedSessionSaysReadyThenItsCatalogThenItsLimits() async throws {
        let harness = try await H.started()
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        let said = harness.events.all.filter {
            switch $0 {
            case .ready, .catalog, .limits, .metrics: true
            default: false
            }
        }
        guard said.count == 4, case .ready(let ready) = said[0], case .metrics(let metrics) = said[1],
              case .catalog(let catalog) = said[2], case .limits(let limits) = said[3]
        else {
            Issue.record("unexpected events: \(said)")
            return
        }
        #expect(ready == AgentReady(
            conversationId: H.thread, model: "gpt-6.2-astra", mode: .rules, cliVersion: "0.172.0", subscription: "chatgpt"))
        #expect(metrics.model == "gpt-6.2-astra")
        #expect(catalog.sessionId == "s1")
        #expect(catalog.models == [
            AgentModelOption(id: "gpt-6.2-astra", label: "GPT-6.2 Astra", efforts: ["low", "high"], defaultEffort: "high"),
            AgentModelOption(id: "gpt-6.2-sol", label: "GPT-6.2 Sol", efforts: ["medium"], defaultEffort: "medium"),
        ])
        #expect(catalog.modes == [.rules, .acceptEdits, .plan, .bypass])
        #expect(catalog.commands.map(\.name) == ["example-skill"])
        #expect(catalog.commands.first?.source == .skill)
        #expect(catalog.commands.first?.summary == "An example skill")
        #expect(limits.windows.map(\.usedPercent) == [12, 40])
        #expect(limits.rejected == false)
        // Nothing of the account but its kind leaves the session.
        #expect(!String(describing: harness.events.all).contains("prolite"))
        #expect(!harness.log.lines.joined().contains("redacted"))
    }

    /// `ready` goes out when the thread's reply is read, before anything the thread then says.
    @Test func readyComesBeforeWhatTheThreadSaysNext() async throws {
        let harness = try await H.started(folderTrusted: false)
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        let events = harness.events.all
        let ready = try #require(events.firstIndex { if case .ready = $0 { true } else { false } })
        // The recorded handshake reports an MCP server starting right after `thread/started`.
        let servers = try #require(events.firstIndex { if case .mcp = $0 { true } else { false } })
        let catalog = try #require(events.firstIndex { if case .catalog = $0 { true } else { false } })
        #expect(ready < servers); #expect(servers < catalog)
    }

    @Test func extraDirectoriesAreNotPassedOnAndTheSessionSaysSo() async throws {
        let transport = ScriptedTransport(H.script(H.untrustedStart))
        let session = CodexSession(
            spec: H.spec(folderTrusted: false, extraDirectories: ["/tmp/octopod-scripted-extra"]), transport: transport,
            clock: { CodexMapping.t0 }, log: { _ in })
        let events = CodexEvents(session.events)
        try await session.start()
        await events.wait { !$0.filter { if case .notice = $0 { true } else { false } }.isEmpty }
        #expect(events.notices == [.warning(CodexSession.extraDirectoriesWarning)])
        #expect(!transport.written.map { ScriptMatcher.text($0) }.joined().contains("octopod-scripted-extra"))
        _ = await session.stop()
    }

    @Test func aSecondStartIsRefused() async throws {
        let harness = try await H.started()
        await #expect(throws: AgentFailure.refused("already started")) { try await harness.session.start() }
        #expect(harness.methods.count == 9)
    }

    // MARK: The thread

    @Test func theThreadIsLoadedWithTheModesPolicyAndTheSpecsModel() async throws {
        let harness = try await H.started(mode: .bypass, model: "gpt-6.2-sol", effort: "low")
        let load = try #require(harness.written.first { $0["method"] == "thread/start" })
        #expect(load["params"] == [
            "cwd": .string(H.cwd), "sandbox": "workspace-write", "approvalPolicy": "never", "model": "gpt-6.2-sol",
            "config": ["model_reasoning_effort": "low"],
        ])
    }

    @Test func resumeResendsTheConfigAndReadsNoTurns() async throws {
        let more: [AgentScript.Step] = [
            CodexStep.expect("thread/resume"),
            CodexStep.reply(["thread": ["id": .string(H.thread), "cliVersion": "0.172.0"], "model": "gpt-6.2-astra", "sandbox": ["type": "readOnly"]]),
        ]
        let script = Array(AgentScript.fixture("codex/handshake").steps.prefix(8)) + more
        let harness = H.make(
            [], then: script + AgentScript.fixture("codex/handshake-reads").steps, folderTrusted: false,
            conversation: .resume(id: H.thread), effort: "high", hooksEnabled: false)
        try await harness.session.start()
        let resume = try #require(harness.written.first { $0["method"] == "thread/resume" })
        #expect(resume["params"] == [
            "threadId": .string(H.thread), "excludeTurns": true, "cwd": .string(H.cwd), "sandbox": "read-only",
            "approvalPolicy": "on-request", "config": ["features.hooks": false, "model_reasoning_effort": "high"],
        ])
        #expect(!harness.methods.contains("thread/start"))
        #expect(!harness.methods.contains("thread/turns/list"))
        await harness.events.wait { $0.contains { if case .ready = $0 { true } else { false } } }
        #expect(harness.events.all.contains(.ready(AgentReady(
            conversationId: H.thread, model: "gpt-6.2-astra", mode: .rules, cliVersion: "0.172.0", subscription: "chatgpt"))))
    }

    /// What `start()` throws for a script that is the first `steps` of the untrusted handshake and then `more`.
    private func failure(
        keeping steps: Int = 8, then more: [AgentScript.Step] = [], folderTrusted: Bool = false, mode: PermissionMode = .rules,
        conversation: AgentLaunchSpec.Conversation? = nil, model: String? = nil, effort: String? = nil
    ) async -> (AgentFailure?, CodexHarness) {
        let fixture = folderTrusted ? "codex/handshake-trusted" : "codex/handshake"
        let harness = H.make(
            [], then: Array(AgentScript.fixture(fixture).steps.prefix(steps)) + more, folderTrusted: folderTrusted, mode: mode,
            conversation: conversation, model: model, effort: effort)
        do {
            try await harness.session.start()
            return (nil, harness)
        } catch {
            return (error, harness)
        }
    }

    @Test func aThreadThatIsNotTheOneAskedForStopsTheSession() async {
        let other = "00000000-0000-4000-8000-000000000002"
        let reply = CodexStep.reply(["thread": ["id": .string(other)], "model": "m", "sandbox": ["type": "readOnly"]])
        let (resumed, harness) = await failure(then: [CodexStep.expect("thread/resume"), reply], conversation: .resume(id: H.thread))
        #expect(resumed == .handshakeFailed("thread mismatch"))
        #expect(harness.transport.inner.stopCalls == 1)
        // A thread id that is not a UUID is no thread: for a resume it is never sent, in a reply it is not accepted.
        let (unsent, quiet) = await failure(conversation: .resume(id: "thr-1"))
        #expect(unsent == .handshakeFailed("thread id"))
        #expect(quiet.methods.isEmpty)
        #expect(quiet.transport.inner.stopCalls == 0)
        #expect(quiet.transport.inner.unmetExpectations == ["step 1: not reached"])
        let named = CodexStep.reply(["thread": ["id": "thr-1"], "model": "m", "sandbox": ["type": "readOnly"]])
        #expect(await failure(then: [CodexStep.expect("thread/start"), named]).0 == .handshakeFailed("unreadable thread"))
    }

    @Test func aForkIsNotLoadedAtLaunch() async {
        let (thrown, harness) = await failure(conversation: .fork(id: H.thread, at: nil))
        #expect(thrown == .unsupported("fork at launch"))
        #expect(harness.methods.isEmpty)
        // Nothing was spawned, so there is nothing to stop; the stream still ends.
        #expect(harness.transport.inner.stopCalls == 0)
        await harness.events.waitForEnd()
        #expect(harness.events.all == [.exited(CodexSession.lostExit)])
        #expect(harness.log.lines.contains("codex session s1: launch refused: fork at launch"))
    }

    @Test func anUnsafeModelOrEffortIsNeverSent() async {
        let (model, first) = await failure(model: "gpt; rm -rf /")
        #expect(model == .launchFailed("unsafe model"))
        #expect(first.methods.isEmpty)
        let (effort, second) = await failure(effort: "-x")
        #expect(effort == .launchFailed("unsafe effort"))
        #expect(second.methods.isEmpty)
    }

    @Test func aWorkingDirectoryThatCannotBeShownAsItIsStartsNothing() async {
        let folders = [
            URL(fileURLWithPath: "/tmp/octopod-scripted/a\u{202E}b"), URL(fileURLWithPath: "/tmp/octopod-scripted/a\u{1B}[31m"),
            URL(fileURLWithPath: "/tmp/" + String(repeating: "d", count: 2_000)), URL(string: "relative/folder") ?? URL(fileURLWithPath: "/"),
        ]
        for folder in folders {
            let spec = AgentLaunchSpec(
                sessionId: "s1", agent: .codex, executable: URL(fileURLWithPath: H.executable), workingDirectory: folder,
                conversation: .new(id: H.thread), mode: .rules, model: nil, effort: nil, extraDirectories: [], folderTrusted: true,
                environment: [:])
            HomeGuard.assertIsolated(spec)
            let transport = ScriptedTransport(AgentScript(steps: []))
            let session = CodexSession(spec: spec, transport: transport, clock: { CodexMapping.t0 }, log: { _ in })
            await #expect(throws: AgentFailure.launchFailed("working directory"), "\(folder)") { try await session.start() }
            #expect(transport.written.isEmpty)
            #expect(transport.stopCalls == 0)
            #expect(transport.unmetExpectations.isEmpty)
        }
    }

    // MARK: Version and account

    @Test func theWrongVersionIsRefusedAtTheHandshake() async {
        let harness = H.make(["codex/wrong-version"])
        await #expect(throws: AgentFailure.versionUnsupported(found: "0.180.0", supported: "0.172")) {
            try await harness.session.start()
        }
        #expect(harness.methods == ["initialize"])
        #expect(harness.transport.inner.stopCalls == 1)
        await harness.events.waitForEnd()
        #expect(harness.events.all.count == 1)
        // No version at all is not a supported one.
        let silent = H.make([], then: [CodexStep.expect("initialize"), CodexStep.reply(["codexHome": "/tmp/x"])])
        await #expect(throws: AgentFailure.versionUnsupported(found: "unknown", supported: "0.172")) {
            try await silent.session.start()
        }
    }

    @Test func anApiKeyAccountStopsBeforeAThread() async {
        let harness = H.make(["codex/api-key"])
        await #expect(throws: AgentFailure.apiKeyInUse) { try await harness.session.start() }
        #expect(harness.methods == ["initialize", "initialized", "account/read"])
        #expect(harness.transport.inner.stopCalls == 1)
        // Every later call says why.
        await #expect(throws: AgentFailure.apiKeyInUse) { _ = try await harness.session.send(codexInput("hi")) }
        await #expect(throws: AgentFailure.apiKeyInUse) { try await harness.session.interrupt() }
    }

    @Test func anyAccountThatIsNotTheSubscriptionStops() async {
        for account: JSONValue in [["type": "amazonBedrock"], ["type": "gcp"], ["type": 3], ["email": "x"], "chatgpt", ["type": "ChatGPT"]] {
            let (thrown, harness) = await failure(keeping: 6, then: [CodexStep.reply(["account": account])])
            #expect(thrown == .apiKeyInUse, "\(account)")
            #expect(!harness.methods.contains("thread/start"))
        }
    }

    @Test func aSignedOutCodexAsksForASignIn() async {
        for reply: JSONValue in [["account": .null, "requiresOpenaiAuth": true], [:]] {
            let (thrown, harness) = await failure(keeping: 6, then: [CodexStep.reply(reply)])
            #expect(thrown == .handshakeFailed("not signed in"))
            await harness.events.waitForEnd()
            #expect(harness.events.notices == [.authRequired])
            #expect(!harness.methods.contains("thread/start"))
        }
    }

    @Test func anAccountThatBecomesAnApiKeyStopsTheSession() async throws {
        let harness = try await H.started([], then: [
            CodexStep.expect("turn/start"),
            CodexStep.note("account/updated", ["authMode": "apikey", "planType": .null]),
            CodexStep.note("item/started", ["item": ["type": "agentMessage", "id": "msg-1", "text": "billed"], "threadId": .string(H.thread)]),
        ])
        await #expect(throws: AgentFailure.apiKeyInUse) { _ = try await harness.session.send(codexInput("go")) }
        await harness.events.waitForEnd()
        #expect(harness.transport.inner.stopCalls == 1)
        // Nothing the process wrote after that is shown.
        #expect(!harness.events.all.contains { $0.codexItem != nil })
        await #expect(throws: AgentFailure.apiKeyInUse) { _ = try await harness.session.send(codexInput("again")) }
        // The subscription saying it is the subscription changes nothing; nor does a signed-out account.
        let fine = try await H.started([], then: CodexStep.turnStarts() + [
            CodexStep.note("account/updated", ["authMode": "chatgpt"]), CodexStep.note("account/updated", ["authMode": .null]),
            CodexStep.turnEnds(),
        ])
        #expect(try await fine.session.send(codexInput("go")) == .startedTurn)
        await fine.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        try await fine.session.apply(.effort("low"))
        #expect(fine.transport.inner.stopCalls == 0)
    }

    // MARK: Trust

    /// What a session whose spec says "trusted" loads its thread with, when `config/read` answers `config`.
    private func loaded(_ config: AgentScript.Step, mode: PermissionMode = .rules) async -> (AgentFailure?, CodexHarness) {
        let reply = CodexStep.reply([
            "thread": ["id": .string(H.thread)], "model": "gpt-6.2-astra", "sandbox": ["type": "readOnly", "networkAccess": false],
        ])
        return await failure(
            keeping: 7, then: [config, CodexStep.expect("thread/start"), reply] + AgentScript.fixture("codex/handshake-reads").steps,
            folderTrusted: true, mode: mode)
    }

    @Test func aFolderCodexDoesNotTrustIsLoadedReadOnlyWhateverTheSpecSays() async throws {
        let own = [H.cwd: "trusted"]
        var overridden = H.trustRead(own)
        var shadowed = H.trustRead(own)
        var unlayered = H.trustRead(own)
        if case .object(var members) = overridden {
            members["config"] = ["projects": [.init(H.cwd): ["trust_level": "untrusted"]]]
            overridden = .object(members)
        }
        if case .object(var members) = shadowed {
            members["config"] = ["projects": [.init(H.cwd): ["trust_level": "trusted"], .init(H.cwd + "/"): ["trust_level": "untrusted"]]]
            shadowed = .object(members)
        }
        if case .object(var members) = unlayered {
            members["layers"] = .null
            unlayered = .object(members)
        }
        let answers: [AgentScript.Step] = [
            CodexStep.reply(["config": ["projects": .null], "layers": []]),
            CodexStep.reply(H.trustRead([H.cwd: "untrusted"])),
            CodexStep.reply(H.trustRead(["/tmp/octopod": "trusted"])),
            // A parent's entry is not the folder's own: Codex decides what a parent covers, not Octopod.
            CodexStep.reply(H.trustRead(["/tmp": "trusted", "/": "trusted"])),
            // Another spelling of the folder is not its entry, and one that disagrees is a veto.
            CodexStep.reply(H.trustRead([H.cwd + "/": "trusted"])),
            CodexStep.reply(H.trustRead([H.cwd: "trusted", H.cwd + "/": "untrusted"])),
            CodexStep.reply(shadowed),
            // Only the user's own config counts: a repository cannot declare itself trusted.
            CodexStep.reply(H.trustRead(own, layer: "project")),
            CodexStep.reply(H.trustRead(own, layer: "sessionFlags")),
            CodexStep.reply(H.trustRead(own, disabled: "untrusted project")),
            CodexStep.reply(unlayered),
            // A layer above the user's says otherwise.
            CodexStep.reply(overridden),
            CodexStep.reply(["projects": [.init(H.cwd): ["trust_level": "trusted"]]]),
            CodexStep.error(-32_601, "no such method"),
        ]
        for answer in answers {
            let (thrown, harness) = await loaded(answer, mode: .acceptEdits)
            #expect(thrown == nil)
            let load = try #require(harness.written.first { $0["method"] == "thread/start" })
            #expect(load["params"]?["sandbox"] == "read-only")
            #expect(load["params"]?["approvalPolicy"] == "on-request")
            await harness.events.wait { $0.contains(.notice(.warning(CodexSession.untrustedFolderWarning))) }
            #expect(harness.events.notices == [.warning(CodexSession.untrustedFolderWarning)])
            let catalog = harness.events.all.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }.first
            #expect(catalog?.modes == [.rules, .plan])
            await #expect(throws: AgentFailure.refused("Codex does not trust this folder")) {
                try await harness.session.apply(.mode(.bypass))
            }
        }
    }

    @Test func aSpecThatSaysUntrustedIsNeverWidenedByCodex() async throws {
        let harness = try await H.started(folderTrusted: false, mode: .acceptEdits)
        #expect(!harness.methods.contains("config/read"))
        let load = try #require(harness.written.first { $0["method"] == "thread/start" })
        #expect(load["params"]?["sandbox"] == "read-only")
        // `ready` names the mode that really runs: an untrusted folder accepts no edits by itself.
        await harness.events.wait { $0.contains { if case .ready = $0 { true } else { false } } }
        let modes = harness.events.all.compactMap { event -> PermissionMode? in
            if case .ready(let ready) = event { ready.mode } else { nil }
        }
        #expect(modes == [.rules])
        await #expect(throws: AgentFailure.refused("Codex does not trust this folder")) {
            try await harness.session.apply(.mode(.acceptEdits))
        }
        // The spec said so itself: there is nothing to warn about.
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        #expect(harness.events.notices.isEmpty)
        #expect(harness.events.all.contains { if case .catalog = $0 { true } else { false } })
    }

    @Test func bypassIsNotStartedInAFolderCodexDoesNotTrust() async {
        let (spec, first) = await failure(mode: .bypass)
        #expect(spec == .refused("Codex does not trust this folder"))
        #expect(!first.methods.contains("thread/start"))
        let (codex, second) = await loaded(CodexStep.reply(["config": ["projects": .null]]), mode: .bypass)
        #expect(codex == .refused("Codex does not trust this folder"))
        #expect(!second.methods.contains("thread/start"))
        #expect(second.transport.inner.stopCalls == 1)
    }

    @Test func anUntrustedThreadThatIsNotReadOnlyStopsTheSession() async {
        for sandbox: JSONValue in [["type": "workspaceWrite"], ["type": "dangerFullAccess"], "readOnly", .null] {
            let reply = CodexStep.reply(["thread": ["id": .string(H.thread)], "model": "m", "sandbox": sandbox])
            let (thrown, harness) = await failure(then: [CodexStep.expect("thread/start"), reply])
            #expect(thrown == .handshakeFailed("unexpected sandbox"), "\(sandbox)")
            #expect(harness.transport.inner.stopCalls == 1)
            await #expect(throws: AgentFailure.notRunning) { _ = try await harness.session.send(codexInput("edit")) }
            // Nothing was announced for a thread that was not accepted.
            await harness.events.waitForEnd()
            #expect(!harness.events.all.contains { if case .ready = $0 { true } else { false } })
        }
    }

    /// A trusted folder's thread must report the sandbox its mode asked for, too.
    @Test func aThreadWithAnotherSandboxThanItsModeStopsTheSession() async throws {
        func load(_ sandbox: JSONValue, mode: PermissionMode) async -> AgentFailure? {
            let reply = CodexStep.reply(["thread": ["id": .string(H.thread)], "model": "m", "sandbox": sandbox])
            let steps = Array(AgentScript.fixture("codex/handshake-trusted").steps.prefix(8))
                + [CodexStep.expect(mode == .plan ? "thread/start" : "thread/start"), reply] + AgentScript.fixture("codex/handshake-reads").steps
            let harness = H.make([], then: steps, mode: mode)
            do throws(AgentFailure) {
                try await harness.session.start()
                return nil
            } catch { return error }
        }
        #expect(await load(["type": "dangerFullAccess"], mode: .rules) == .handshakeFailed("unexpected sandbox"))
        #expect(await load(["type": "externalSandbox"], mode: .bypass) == .handshakeFailed("unexpected sandbox"))
        #expect(await load(["type": "readOnly"], mode: .rules) == .handshakeFailed("unexpected sandbox"))
        #expect(await load(["type": "workspaceWrite"], mode: .plan) == .handshakeFailed("unexpected sandbox"))
        #expect(await load(["type": "workspaceWrite"], mode: .acceptEdits) == nil)
        #expect(await load(["type": "readOnly"], mode: .plan) == nil)
    }

    // MARK: Failures on the way

    @Test func aProcessThatCannotBeSpawnedIsALaunchFailure() async {
        let transport = ScriptedTransport(AgentScript(steps: []), startFailure: .spawnFailed(errno: ENOENT))
        let log = CodexLog()
        let session = CodexSession(spec: H.spec(), transport: transport, clock: { CodexMapping.t0 }, log: { log.add($0) })
        let events = CodexEvents(session.events)
        await #expect(throws: AgentFailure.launchFailed("spawn")) { try await session.start() }
        await events.waitForEnd()
        #expect(events.all == [.exited(CodexSession.lostExit)])
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("hi")) }
        #expect(log.lines.contains("codex session s1: launch failed"))
    }

    @Test func aProcessThatDiesInTheHandshakeFailsTheStart() async {
        let (thrown, harness) = await failure(keeping: 6, then: [.exit(1, stderr: "boom")])
        #expect(thrown == .handshakeFailed("process ended"))
        await harness.events.waitForEnd()
        #expect(harness.events.all.last == .exited(AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "boom")))
    }

    @Test func aProcessThatDiesAtAnyLaterStepFailsTheStartToo() async {
        // While Codex is asked about the folder's trust.
        let (asking, _) = await failure(keeping: 7, then: [.exit(1, stderr: "")], folderTrusted: true)
        #expect(asking == .handshakeFailed("process ended"))
        // After the thread is loaded, during the optional reads: `ready` was said, and then the end.
        let (reading, harness) = await failure(keeping: 12, then: [CodexStep.expect("account/rateLimits/read"), .exit(0, stderr: "")])
        #expect(reading == .handshakeFailed("process ended"))
        await harness.events.waitForEnd()
        #expect(harness.events.all.contains { if case .ready = $0 { true } else { false } })
        #expect(!harness.events.all.contains { if case .catalog = $0 { true } else { false } })
        #expect(harness.events.all.last == .exited(ScriptedTransport.idleExit))
        #expect(harness.methods.last == "account/rateLimits/read")
    }

    @Test func anApiKeyAccountSeenDuringTheReadsStopsTheStart() async {
        let key = CodexStep.note("account/updated", ["authMode": "apikey"])
        let (thrown, harness) = await failure(keeping: 12, then: [CodexStep.expect("account/rateLimits/read"), key])
        #expect(thrown == .apiKeyInUse)
        await harness.events.waitForEnd()
        #expect(!harness.events.all.contains { if case .catalog = $0 { true } else { false } })
        #expect(harness.methods.last == "account/rateLimits/read")
        await #expect(throws: AgentFailure.apiKeyInUse) { _ = try await harness.session.send(codexInput("hi")) }
    }

    @Test func anUnsafeEffortOfTheThreadIsNotSentBack() async throws {
        let steps = Array(AgentScript.fixture("codex/handshake").steps.prefix(9)) + [
            CodexStep.reply(["thread": ["id": .string(H.thread)], "model": "gpt-6.2-astra", "reasoningEffort": "high; rm", "sandbox": ["type": "readOnly"]]),
        ] + AgentScript.fixture("codex/handshake-reads").steps + CodexStep.turnStarts()
        let harness = H.make([], then: steps, folderTrusted: false)
        try await harness.session.start()
        _ = try await harness.session.send(codexInput("go"))
        #expect(harness.written.last?["params"]?["effort"] == nil)
        #expect(harness.written.last?["params"]?["collaborationMode"]?["settings"] == ["model": "gpt-6.2-astra"])
    }

    // MARK: The catalog

    @Test func theCatalogKeepsOnlyWhatCanBeShownAndSentAsItCame() {
        let models: JSONValue = ["data": [
            ["id": "gpt-6.2-astra", "displayName": "GPT \u{1B}[31mAstra\u{202E}", "supportedReasoningEfforts": [
                ["reasoningEffort": "low"], ["reasoningEffort": "x; rm"], ["description": "no name"], "high", ["reasoningEffort": "high"],
            ], "defaultReasoningEffort": "-bad"],
            ["id": "gpt-6.2-astra", "displayName": "A second one under the same id"],
            ["id": "bare"], ["id": "blank", "displayName": "\u{202E}"],
            ["id": "rm -rf /", "displayName": "Unsafe id"], ["id": ""], ["id": 7], ["displayName": "No id"], "text", .null,
            ["id": "hidden-one", "hidden": true],
        ]]
        let skills: JSONValue = ["data": [
            ["cwd": "/ws", "skills": [
                ["name": "review", "description": "Long form", "shortDescription": "Short\u{1B}[0m form"],
                ["name": "review", "description": "Again"], ["name": "plain"], ["name": "off", "enabled": false],
                ["name": "two words"], ["name": "rtl\u{202E}"], ["name": ""], ["name": 3], ["description": "nameless"],
                ["name": .string(String(repeating: "n", count: 200))], ["name": "🙂"],
            ]],
            ["cwd": "/other"], "text",
        ]]
        let modes: JSONValue = ["data": [["name": "Default", "mode": "default"], ["name": "Plan", "mode": "plan"], ["mode": 3], "x"]]
        let catalog = CodexSession.catalog(sessionId: "s1", models: models, modes: modes, skills: skills, trusted: true)
        #expect(catalog.models == [
            AgentModelOption(id: "gpt-6.2-astra", label: "GPT Astra", efforts: ["low", "high"], defaultEffort: nil),
            AgentModelOption(id: "bare", label: "bare", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "blank", label: "blank", efforts: [], defaultEffort: nil),
        ])
        #expect(catalog.commands.map(\.name) == ["review", "plain", "🙂"])
        #expect(catalog.commands.map(\.summary) == ["Short form", "", ""])
        #expect(catalog.commands.allSatisfy { $0.source == .skill && $0.route == .passthrough && !$0.changesUserConfig && $0.aliases.isEmpty })
        #expect(catalog.modes == [.rules, .acceptEdits, .plan, .bypass])
        #expect(catalog.agents.isEmpty); #expect(catalog.mcp.isEmpty)
    }

    @Test func theCatalogOffersWritableModesOnlyInATrustedFolderAndPlanOnlyWhenCodexListsIt() {
        let plan: JSONValue = ["data": [["mode": "plan"]]]
        let none: JSONValue = ["data": [["mode": "default"]]]
        func modes(_ list: JSONValue?, trusted: Bool) -> [PermissionMode] {
            CodexSession.catalog(sessionId: "s1", models: nil, modes: list, skills: nil, trusted: trusted).modes
        }
        #expect(modes(plan, trusted: true) == [.rules, .acceptEdits, .plan, .bypass])
        #expect(modes(plan, trusted: false) == [.rules, .plan])
        #expect(modes(none, trusted: true) == [.rules, .acceptEdits, .bypass])
        #expect(modes(none, trusted: false) == [.rules])
        for unreadable: JSONValue? in [nil, .null, [:], ["data": "plan"], ["data": [["mode": "Plan"]]]] {
            #expect(modes(unreadable, trusted: false) == [.rules])
        }
    }

    @Test func theCatalogIsBounded() {
        let many = (0..<2_000).map { JSONValue.object(["id": .string("m\($0)"), "name": .string("s\($0)")]) }
        let efforts = (0..<100).map { JSONValue.object(["reasoningEffort": .string("e\($0)")]) }
        let folders = (0..<40).map { _ in JSONValue.object(["skills": .array(many)]) }
        let catalog = CodexSession.catalog(
            sessionId: "s1", models: ["data": .array(many + [["id": "big", "supportedReasoningEfforts": .array(efforts)]])], modes: nil,
            skills: ["data": .array(folders)], trusted: false)
        #expect(catalog.models.count == WireField.maxListCount)
        #expect(catalog.commands.count == WireField.maxListCount)
        let one = CodexSession.catalog(
            sessionId: "s1", models: ["data": [["id": "big", "supportedReasoningEfforts": .array(efforts)]]], modes: nil, skills: nil, trusted: false)
        #expect(one.models.first?.efforts.count == CodexSession.maxEfforts)
    }

    @Test func aRefusedHandshakeRequestFailsTheStart() async {
        let (initialize, _) = await failure(keeping: 2, then: [CodexStep.error(-32_600, "Invalid request")])
        #expect(initialize == .refused("rpc error -32600"))
        let (thread, harness) = await failure(then: [CodexStep.expect("thread/start"), CodexStep.error(-32_603, "secret detail")])
        #expect(thread == .refused("rpc error -32603"))
        #expect(!harness.log.lines.joined().contains("secret detail"))
    }

    @Test func aHandshakeRequestThatIsNeverAnsweredTimesOutOnTheInjectedClock() async {
        let clock = CodexClock()
        let harness = H.make([], then: Array(AgentScript.fixture("codex/handshake").steps.prefix(4)) + [.expectAny(capture: [:])], clock: clock)
        async let outcome: AgentFailure? = {
            do throws(AgentFailure) {
                try await harness.session.start()
                return nil
            } catch {
                return error
            }
        }()
        #expect(await codexEventually { harness.methods.contains("account/read") })
        // Nothing times out while the clock stands still.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(harness.transport.inner.stopCalls == 0)
        clock.advance(by: 29)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(harness.transport.inner.stopCalls == 0)
        clock.advance(by: 1)
        #expect(await outcome == .timedOut("account/read"))
        #expect(harness.transport.inner.stopCalls == 1)
    }

    @Test func theReadsAfterTheThreadAreOptional() async throws {
        // Each is refused: the session starts all the same, with what it has.
        let refused: [AgentScript.Step] = ["account/rateLimits/read", "model/list", "collaborationMode/list", "skills/list"].flatMap {
            [CodexStep.expect($0), CodexStep.error(-32_601, "no")]
        }
        let (thrown, harness) = await failure(keeping: 12, then: refused)
        #expect(thrown == nil)
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        let catalog = harness.events.all.compactMap { if case .catalog(let catalog) = $0 { catalog } else { nil } }.first
        #expect(catalog == SessionCatalog(sessionId: "s1", commands: [], agents: [], models: [], modes: [.rules], mcp: []))
        #expect(!harness.events.all.contains { if case .limits = $0 { true } else { false } })
    }

    @Test func afterOneOptionalReadTimesOutTheOthersAreSkipped() async throws {
        let clock = CodexClock()
        let harness = H.make([], then: Array(AgentScript.fixture("codex/handshake").steps.prefix(12)) + [.expectAny(capture: [:])],
                             folderTrusted: false, clock: clock)
        async let started: Void = harness.session.start()
        #expect(await codexEventually { harness.methods.contains("account/rateLimits/read") })
        clock.advance(by: 31)
        try await started
        #expect(harness.methods.last == "account/rateLimits/read")
        #expect(harness.log.lines.contains { $0.contains("requests timed out: 1") })
    }

    // MARK: The launch line

    @Test func theChildNeverInheritsAnApiKey() throws {
        let inherited = [
            "PATH": "/usr/bin", "OPENAI_API_KEY": "sk-x", "CODEX_API_KEY": "sk-y", "ANTHROPIC_API_KEY": "sk-z", "CODEX_HOME": "/tmp/other",
            "CLAUDE_CONFIG_DIR": "/tmp/octopod-scripted/claude", "MC_SOCKET": "/tmp/s", "LANG": "en_US.UTF-8",
        ]
        let made = Mutex<[TransportSpec]>([])
        let session = CodexSession.make(
            spec: H.spec(environment: inherited),
            makeTransport: { spec in
                made.withLock { $0.append(spec) }
                return ScriptedTransport(AgentScript(steps: []))
            },
            clock: { CodexMapping.t0 }, log: { _ in })
        _ = session
        let spec = try #require(made.withLock { $0 }.first)
        #expect(spec.environment == ["PATH": "/usr/bin", "CLAUDE_CONFIG_DIR": "/tmp/octopod-scripted/claude", "LANG": "en_US.UTF-8"])
        #expect(spec.arguments == ["app-server", "-c", "check_for_update_on_startup=false"])
        #expect(spec.executable.path == H.executable)
        #expect(spec.workingDirectory.path == H.cwd)
        HomeGuard.assertIsolated(spec)
    }

    @Test func turningHooksOffReachesTheLaunchLineAndTheThread() async throws {
        let made = Mutex<[TransportSpec]>([])
        let transport = ScriptedTransport(H.script(H.untrustedStart))
        let session = CodexSession.make(
            spec: H.spec(folderTrusted: false),
            makeTransport: { spec in
                made.withLock { $0.append(spec) }
                return transport
            },
            clock: { CodexMapping.t0 }, hooksEnabled: false, log: { _ in })
        #expect(made.withLock { $0 }.first?.arguments == ["app-server", "--disable", "hooks", "-c", "check_for_update_on_startup=false"])
        try await session.start()
        #expect(transport.written.first { $0["method"] == "thread/start" }?["params"]?["config"] == ["features.hooks": false])
        // With hooks on, as by default, nothing about them is sent.
        let plain = try await H.started(folderTrusted: false)
        #expect(plain.written.first { $0["method"] == "thread/start" }?["params"]?["config"] == [:])
    }
}
