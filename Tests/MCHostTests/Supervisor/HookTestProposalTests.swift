import CryptoKit
import MCCore
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// S17: the doctor proposes a test of one of the user's hooks; the user's click runs it once,
/// as the user, if the config still has it, and the diagnosis continues with the result.
/// Every home here is a temporary one with made-up hooks; no hook of the user's runs.
@Suite(.timeLimit(.minutes(1))) struct HookTestProposalTests {
    static let codexHooks = #"{"hooks": {"PostToolUse": [{"hooks": [{"type": "command", "command": "node ~/.codex/hooks/a.js"}]}]}}"#
    static let doctor = SupervisorContext(area: .doctor, excerpt: "")
    static let messageId = UUID(uuidString: "00000000-0000-4000-8000-0000000000e1")!

    /// A service whose home holds `hooks` as its Codex hooks file.
    func withDoctor(hooks: String = Self.codexHooks, _ body: (ServiceHarness, HookTestFolder) async throws -> Void) async throws {
        try await withService { h in
            let folder = try HookTestFolder()
            defer { folder.cleanup() }
            try writeHooks(hooks, in: h)
            try await body(h, folder)
        }
    }

    func writeHooks(_ text: String, in h: ServiceHarness) throws {
        let codex = h.home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: codex.appendingPathComponent("hooks.json"))
    }

    func context(_ h: ServiceHarness, project: Bool = false) -> ToolContext {
        var context = ToolContext(
            kind: .doctor, files: project ? ProjectFiles(root: h.project.root)?.hidingAgentConfig : nil, allowsPanelProposals: true)
        context.home = h.home.path
        return context
    }

    func propose(_ h: ServiceHarness, _ input: [String: JSONValue]) async -> Result<ThreadAction, ToolRefusal> {
        await DoctorProposalTools.propose(.object(input), context(h))
    }

    /// The doctor proposes the test in the panel's thread: the message carrying it.
    func proposed(_ h: ServiceHarness, _ input: [String: JSONValue] = ["agent": "codex", "event": "PostToolUse", "hook": 0])
        async throws -> ThreadMessage
    {
        h.http.enqueue(.reply(Responses.toolUse(DoctorProposalTools.proposeHookTest, .object(input))))
        #expect(await h.sendGlobal("why does my codex hook fail?", Self.doctor) == [])
        await h.service.waitForRuns()
        return try #require(try SupervisorStore(store: h.store).globalThread().last { if case .hookTest? = $0.action { true } else { false } })
    }

    func click(_ h: ServiceHarness, _ id: UUID, _ processes: FakeHookProcesses, _ folder: HookTestFolder) async -> [ServerMessage] {
        let replies = await h.service.runHookTest(id, with: folder.runner(processes), client: nil)
        await h.service.waitForRuns()
        return replies
    }

    @Test func theProposalCarriesTheHostsCommandNotTheModels() async throws {
        try await withDoctor { h, _ in
            #expect(await propose(h, ["agent": "codex", "event": "PostToolUse", "hook": 0]) == .success(.hookTest(
                agent: .codex, event: "PostToolUse", command: "node ~/.codex/hooks/a.js", source: "~/.codex/hooks.json",
                sample: HookReplyShape.defaultSample(agent: .codex, event: "PostToolUse"))))
            // A command of the model's has nowhere to go: the schema takes none, and extra fields change nothing.
            let extra = await propose(h, ["agent": "codex", "event": "PostToolUse", "hook": 0, "command": "rm -rf ~"])
            guard case .success(.hookTest(_, _, let command, _, _)) = extra else { Issue.record("should propose"); return }
            #expect(command == "node ~/.codex/hooks/a.js")
            // A sample of its own is re-written compact, keys in order.
            #expect(await propose(h, ["agent": "codex", "event": "PostToolUse", "hook": 0, "sample": #"{ "b": 1, "a": "x/y" }"#])
                == .success(.hookTest(agent: .codex, event: "PostToolUse", command: "node ~/.codex/hooks/a.js",
                                      source: "~/.codex/hooks.json", sample: #"{"a":"x/y","b":1}"#)))
            #expect(await propose(h, ["agent": "codex", "event": "PostToolUse", "hook": 0, "sample": .null])
                == .success(.hookTest(agent: .codex, event: "PostToolUse", command: "node ~/.codex/hooks/a.js",
                                      source: "~/.codex/hooks.json", sample: HookReplyShape.defaultSample(agent: .codex, event: "PostToolUse"))))
        }
    }

    @Test func aProjectsHookNamesItsFileUnderTheProject() async throws {
        try await withDoctor { h, _ in
            let settings = h.project.root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
            try Data(#"{"hooks": {"Stop": [{"hooks": [{"command": "./check.sh"}]}]}}"#.utf8).write(to: settings.appendingPathComponent("settings.json"))
            let result = await DoctorProposalTools.propose(
                .object(["agent": "claude", "event": "Stop", "hook": 0]), context(h, project: true))
            guard case .success(.hookTest(.claude, "Stop", "./check.sh", let source, _)) = result else {
                Issue.record("should propose: \(result)")
                return
            }
            #expect(source.hasSuffix("/.claude/settings.json") && !source.hasPrefix("~"))
            #expect(DoctorProposalTools.place(
                agent: .claude, event: "Stop", command: "./check.sh", source: source, home: h.home.path, projects: [h.path])
                == .project(h.path))
            #expect(DoctorProposalTools.place(
                agent: .claude, event: "Stop", command: "./check.sh", source: source, home: h.home.path, projects: []) == nil)
            #expect(DoctorProposalTools.place(
                agent: .claude, event: "Stop", command: "./check.sh", source: source, home: "", projects: [h.path]) == nil)
        }
    }

    @Test func anUnknownHookOrANonJSONSampleIsRefused() async throws {
        try await withDoctor { h, _ in
            let base: [String: JSONValue] = ["agent": "codex", "event": "PostToolUse", "hook": 0]
            func with(_ changes: [String: JSONValue]) -> [String: JSONValue] { base.merging(changes) { _, new in new } }
            let unknown = DoctorProposalTools.unknownHook.reason
            let cases: [([String: JSONValue], String)] = [
                (with(["hook": 1]), unknown), (with(["hook": -1]), unknown), (with(["event": "Stop"]), unknown),
                (with(["agent": "claude"]), unknown),
                (with(["agent": "gemini"]), DoctorReadTools.unknownAgent.reason), (with(["agent": "unknown"]), DoctorReadTools.unknownAgent.reason),
                (with(["hook": 0.5]), DoctorReadTools.missingArguments.reason), (with(["hook": "0"]), DoctorReadTools.missingArguments.reason),
                (with(["hook": .number(.infinity)]), DoctorReadTools.missingArguments.reason),
                (with(["hook": .number(1e12)]), DoctorReadTools.missingArguments.reason),
                (["agent": "codex", "hook": 0], DoctorReadTools.missingArguments.reason),
                (with(["sample": "not json"]), DoctorProposalTools.badSample.reason),
                (with(["sample": "[1, 2]"]), DoctorProposalTools.badSample.reason),
                (with(["sample": .object([:])]), DoctorProposalTools.badSample.reason),
                (with(["sample": .string(#"{"a": ""# + String(repeating: "x", count: 4 << 10) + #""}"#)]), DoctorProposalTools.badSample.reason),
                (with(["sample": .string("{\"a\": \"\u{202E}x\"}")]), DoctorProposalTools.badSample.reason),
            ]
            for (input, reason) in cases {
                #expect(await propose(h, input) == .failure(ToolRefusal(reason)), "\(input)")
            }
            // An escaped control character stays escaped: the card shows exactly what the hook reads.
            #expect(await propose(h, with(["sample": #"{"a": "\u001b[31m"}"#])) == .success(.hookTest(
                agent: .codex, event: "PostToolUse", command: "node ~/.codex/hooks/a.js", source: "~/.codex/hooks.json",
                sample: #"{"a":"\u001b[31m"}"#)))
            var homeless = context(h)
            homeless.home = ""
            #expect(await DoctorProposalTools.propose(.object(base), homeless) == .failure(DoctorReadTools.noHome))
        }
    }

    @Test func aCommandACardCannotShowIsNeverProposed() async throws {
        let hidden = #"{"hooks": {"Stop": [{"hooks": [{"command": "echo ok‮ #"}]}]}}"#
        try await withDoctor(hooks: hidden) { h, _ in
            #expect(await propose(h, ["agent": "codex", "event": "Stop", "hook": 0]) == .failure(DoctorProposalTools.unshowable))
        }
    }

    @Test func theToolIsTheDoctorsAndWorksInThePanel() {
        let tool = DoctorProposalTools.hookTest
        #expect(tool.kinds == [.doctor] && tool.worksInPanel && !tool.isReadOnly && !tool.needsProject)
        #expect(DoctorProposalTools.group.guidance
            == "To reproduce a hook failure call propose_hook_test; the user runs it and you get the result.")
        #expect(SupervisorAgent.defaultText(for: .hookTest(agent: .codex, event: "Stop", command: "c", source: "s", sample: "{}"))
            == SupervisorAgent.hookTestProposalText)
        #expect(!SupervisorTools.registry.offered(in: ToolContext(kind: .chat, allowsProposals: true, allowsPanelProposals: true))
            .contains { $0.name == DoctorProposalTools.proposeHookTest })
    }

    @Test func theActionTravelsWhole() throws {
        let action = ThreadAction.hookTest(agent: .claude, event: "Stop", command: "a \"b\"", source: "~/.claude/settings.json", sample: "{}")
        let data = try JSONEncoder().encode(action)
        #expect(try JSONDecoder().decode(ThreadAction.self, from: data) == action)
        #expect(String(decoding: data, as: UTF8.self).contains(#""hookTest":"#))
        let bytes = SupervisorService.actionBytes(action)
        #expect(bytes >= data.count)
        // A message carries it, and an older peer's unknown agent reads as unknown.
        let odd = #"{"hookTest":{"agent":"gemini","event":"Stop","command":"c","source":"s","sample":"{}"}}"#
        #expect(try JSONDecoder().decode(ThreadAction.self, from: Data(odd.utf8)) == .hookTest(
            agent: .unknown, event: "Stop", command: "c", source: "s", sample: "{}"))
        #expect(PresenceStatement.hookTest(messageId: Self.messageId).message(signedAt: Date(timeIntervalSince1970: 7))
            == Data("mc-presence-1|hook-test|\(Self.messageId.uuidString.lowercased())|7".utf8))
    }

    @Test func itRunsInAnEmptyFolderWithTheSampleOnStdinAndAScrubbedEnvironment() async throws {
        try await withDoctor { h, folder in
            let message = try await proposed(h)
            let processes = FakeHookProcesses()
            _ = await click(h, message.id, processes, folder)
            let seen = try #require(processes.seen.first)
            let sample = HookReplyShape.defaultSample(agent: .codex, event: "PostToolUse")
            #expect(seen.call.executable.path == "/bin/sh")
            #expect(seen.call.args == ["-c", "node ~/.codex/hooks/a.js"])
            #expect(seen.call.stdin == Data(sample.utf8))
            #expect(seen.call.environment["ANTHROPIC_API_KEY"] == nil && seen.call.environment["OPENAI_API_KEY"] == nil)
            #expect(seen.folder == [])
            #expect(!FileManager.default.fileExists(atPath: seen.call.cwd.path))
        }
    }

    @Test func theClickRunsOnlyIfTheConfigStillHasThatCommand() async throws {
        try await withDoctor { h, folder in
            let message = try await proposed(h)
            try writeHooks(Self.codexHooks.replacingOccurrences(of: "a.js", with: "b.js"), in: h)
            let processes = FakeHookProcesses()
            #expect(await click(h, message.id, processes, folder) == [.error("the hook changed since this was proposed")])
            #expect(processes.calls.isEmpty)
            // Its event changed, or the file is gone: the same.
            try writeHooks(Self.codexHooks.replacingOccurrences(of: "PostToolUse", with: "PreToolUse"), in: h)
            #expect(await click(h, message.id, processes, folder) == [.error(SupervisorService.hookChanged)])
            try FileManager.default.removeItem(at: h.home.appendingPathComponent(".codex/hooks.json"))
            #expect(await click(h, message.id, processes, folder) == [.error(SupervisorService.hookChanged)])
            #expect(processes.calls.isEmpty)
            // Put back, it runs.
            try writeHooks(Self.codexHooks, in: h)
            h.http.enqueue(.reply(Responses.text("It echoes.")))
            #expect(await click(h, message.id, processes, folder) == [])
            #expect(processes.calls.count == 1)
        }
    }

    @Test func aSecondClickRunsNothing() async throws {
        try await withDoctor { h, folder in
            let message = try await proposed(h)
            let processes = FakeHookProcesses()
            h.http.enqueue(.reply(Responses.text("It echoes.")))
            #expect(await click(h, message.id, processes, folder) == [])
            #expect(await click(h, message.id, processes, folder) == [.error("this test already ran")])
            #expect(processes.calls.count == 1)
            // Every client is told it ran when it opens the thread.
            let state = try await h.service.globalState()
            #expect(state.first { $0.id == message.id }?.started != nil)
            #expect(state.filter { $0.id != message.id }.allSatisfy { $0.started == nil })
        }
    }

    @Test func onlyAHookTestOfThePanelsThreadRuns() async throws {
        try await withDoctor { h, folder in
            h.http.enqueue(.reply(Responses.text("Plain answer.")))
            #expect(await h.sendGlobal("hello", Self.doctor) == [])
            await h.service.waitForRuns()
            let processes = FakeHookProcesses()
            let thread = try SupervisorStore(store: h.store).globalThread()
            for id in thread.map(\.id) + [UUID()] {
                #expect(await click(h, id, processes, folder) == [.error(SupervisorService.unknownHookTest)])
            }
            #expect(processes.calls.isEmpty)
        }
    }

    @Test func theResultIsAThreadMessageAndADoctorRunContinuesWithIt() async throws {
        try await withDoctor { h, folder in
            let message = try await proposed(h)
            let (recorder, _) = await h.openGlobal()
            defer { recorder.stop() }
            let echoed = HookReplyShape.defaultSample(agent: .codex, event: "PostToolUse")
            let processes = FakeHookProcesses(HookProcessOutput(
                status: 0, timedOut: false, stdout: Data(echoed.utf8), stderr: Data("API_TOKEN=FAKESTDERR\n```\nbreak out".utf8)))
            h.http.enqueue(.reply(Responses.text("It prints its input back; wrap it in the adapter.")))
            #expect(await click(h, message.id, processes, folder) == [])
            let thread = try SupervisorStore(store: h.store).globalThread()
            let result = try #require(thread.first { $0.contextLabel == SupervisorService.hookTestLabel })
            #expect(result.role == .supervisor && result.action == nil)
            #expect(result.body.contains("exit 0"))
            #expect(result.body.contains("Verdict: Codex expects one JSON reply object; this printed its input back."))
            #expect(result.body.contains("Command: node ~/.codex/hooks/a.js"))
            #expect(result.body.contains("````\n"))
            expectNoSecret(result.body)
            #expect(thread.last?.body == "It prints its input back; wrap it in the adapter.")
            #expect(try h.globalRows().map(\.kind) == ["doctor", "doctor"])
            #expect(try h.globalRows().last?.status == "ok")
            // The run read the result as the host's, fenced, with the doctor's tools.
            let request = try #require(h.http.requests.last)
            #expect(request.text.contains(SupervisorPrompts.continuationLead))
            #expect(request.text.contains("source: the hook test's result"))
            #expect(request.json.toolNames.contains(DoctorProposalTools.proposeHookTest))
            #expect(await recorder.waitFor { $0.compactMap(\.threadValue).contains { $0.id == result.id } })
        }
    }

    /// The user asks once; each continuation proposes the next test. The fourth result is
    /// posted and no run reads it.
    @Test func afterThreeContinuationsTheResultIsPostedAndNoRunStarts() async throws {
        try await withDoctor { h, folder in
            let processes = FakeHookProcesses()
            var message = try await proposed(h)
            let input: JSONValue = ["agent": "codex", "event": "PostToolUse", "hook": 0]
            for _ in 1...3 {
                h.http.enqueue(.reply(Responses.toolUse(DoctorProposalTools.proposeHookTest, input)))
                #expect(await click(h, message.id, processes, folder) == [])
                message = try #require(try SupervisorStore(store: h.store).globalThread().last)
                guard case .hookTest? = message.action else { Issue.record("the continuation should propose"); return }
            }
            #expect(await click(h, message.id, processes, folder) == [])
            let thread = try SupervisorStore(store: h.store).globalThread()
            #expect(thread.filter { $0.contextLabel == SupervisorService.hookTestLabel }.count == 4)
            #expect(thread.last?.contextLabel == SupervisorService.hookTestLabel)
            #expect(processes.calls.count == 4)
            // The user's question and three continuations.
            #expect(try h.globalRows().count == 1 + 3)
            #expect(SupervisorService.continuations(in: thread) == 4)
            // A new message from the user starts the count again.
            let host = { (label: String?) in
                ThreadMessage(id: UUID(), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "", at: Date(), ideaId: nil,
                              contextLabel: label)
            }
            let user = ThreadMessage(id: UUID(), projectPath: ThreadMessage.globalThread, role: .user, body: "", at: Date(), ideaId: nil,
                                     contextLabel: SupervisorService.hookTestLabel)
            #expect(SupervisorService.continuations(in: [host("Hook test"), host(nil), host("Hook test")]) == 2)
            #expect(SupervisorService.continuations(in: [host("Hook test"), user, host(nil)]) == 0)
        }
    }

    @Test func aRefusedContinuationStillPostsTheResult() async throws {
        try await withDoctor { h, folder in
            let message = try await proposed(h)
            await h.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, enabled: false))
            let processes = FakeHookProcesses()
            #expect(await click(h, message.id, processes, folder) == [.error("the supervisor is turned off")])
            #expect(processes.calls.count == 1)
            #expect(try SupervisorStore(store: h.store).globalThread().last?.contextLabel == SupervisorService.hookTestLabel)
            #expect(try h.globalRows().count == 1)
        }
    }

    @Test func theResultBodyStaysWithinAMessage() {
        let big = String(repeating: "y", count: HookTestRunner.shownBytes)
        let result = HookTestRunner.Result(status: nil, timedOut: true, seconds: 10, stdout: big, stderr: big, verdict: "v")
        let spec = SupervisorService.HookTestSpec(agent: .codex, event: "Stop", command: "c", source: "~/.codex/hooks.json", sample: "{}")
        let body = SupervisorService.resultBody(result, of: spec)
        #expect(body.utf8.count <= SupervisorService.maxThreadMessageBytes)
        #expect(body.contains("killed after 10 s (timed out)") && body.hasSuffix("```"))
        let none = HookTestRunner.Result(status: nil, timedOut: false, seconds: 0, stdout: "", stderr: "", verdict: "v")
        #expect(SupervisorService.resultBody(none, of: spec).contains("did not run\nVerdict: v\n\nstdout:\n(nothing)\n\nstderr:\n(nothing)"))
        #expect(SupervisorService.block("a\n") == "```\na\n```")
        #expect(SupervisorService.ending(HookTestRunner.Result(status: 1, timedOut: false, seconds: 0.5, stdout: "", stderr: "", verdict: ""))
            == "exit 1 · 0.50 s")
    }
}

/// The click through the engine: a laptop needs a fresh presence proof for it.
@Suite(.timeLimit(.minutes(1))) struct HookTestEngineTests {
    @Test func aLaptopNeedsPresence() async throws {
        try await withService { h in
            let tests = HookTestProposalTests()
            try tests.writeHooks(HookTestProposalTests.codexHooks, in: h)
            let message = try await tests.proposed(h)
            let harness = try EngineHarness()
            defer { harness.cleanup() }
            let engine = HostEngine(
                store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
                tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
                notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
                clock: { harness.clock.now }, supervisor: h.service, git: .none(hostRoot: harness.paths.root), review: .none,
                agentEnvironment: { ["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "never-passed-on"] })
            let processes = FakeHookProcesses()
            await engine.useHookProcesses(processes)
            let laptop = LaptopKey()
            let client = ClientOutbox()
            client.setFeatures(ClientFeature.current)
            client.setPresence(.remote(key: laptop.raw))
            #expect(await engine.handle(.runHookTest(messageId: message.id), client: client) == [.error(PresenceGate.Refusal.missing.message)])
            let other = try laptop.proof(.hookTest(messageId: UUID()), at: harness.clock.now)
            #expect(await engine.handle(.runHookTest(messageId: message.id, proof: other), client: client)
                == [.error(PresenceGate.Refusal.invalid.message)])
            #expect(processes.calls.isEmpty)
            h.http.enqueue(.reply(Responses.text("Read it.")))
            let proof = try laptop.proof(.hookTest(messageId: message.id), at: harness.clock.now)
            #expect(await engine.handle(.runHookTest(messageId: message.id, proof: proof), client: client) == [])
            await h.service.waitForRuns()
            let call = try #require(processes.calls.first)
            #expect(call.environment == ["PATH": "/usr/bin:/bin"])
            #expect(call.cwd.path.hasPrefix(FileManager.default.temporaryDirectory.path))
            #expect(!FileManager.default.fileExists(atPath: call.cwd.path))
            // The Studio's own window needs none; the test already ran.
            #expect(await engine.handle(.runHookTest(messageId: message.id), client: nil) == [.error(SupervisorService.hookTestRan)])
        }
    }

    @Test func withoutASupervisorNothingRuns() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        #expect(await harness.engine.handle(.runHookTest(messageId: UUID()), client: nil) == [.error("supervisor not available")])
    }
}
