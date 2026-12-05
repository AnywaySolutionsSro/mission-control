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
            guard case .success(.hookTest(_, _, let command, _, _, _)) = extra else { Issue.record("should propose"); return }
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

    /// Writes the project's Claude settings with one Stop hook, and (when `trusted`) Claude's
    /// trust flag for the project in the home's `~/.claude.json`.
    func projectHook(_ h: ServiceHarness, trusted: Bool?, command: String = "./check.sh") throws {
        let settings = h.project.root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try Data(#"{"hooks": {"Stop": [{"hooks": [{"command": "\#(command)"}]}]}}"#.utf8).write(to: settings.appendingPathComponent("settings.json"))
        let real = try #require(ProjectFiles.realPath(h.project.root.path))
        let flag = trusted.map { #"{"hasTrustDialogAccepted": \#($0)}"# } ?? "{}"
        try Data(#"{"projects": {"\#(real)": \#(flag)}}"#.utf8).write(to: h.home.appendingPathComponent(".claude.json"))
    }

    @Test func aProjectsHookIsTestedOnlyWhenTheAgentTrustsTheProject() async throws {
        try await withDoctor { h, folder in
            for trust in [false, nil] as [Bool?] {
                try projectHook(h, trusted: trust)
                #expect(await DoctorProposalTools.propose(.object(["agent": "claude", "event": "Stop", "hook": 0]), context(h, project: true))
                    == .failure(DoctorProposalTools.untrusted))
            }
            try projectHook(h, trusted: true)
            let result = await DoctorProposalTools.propose(.object(["agent": "claude", "event": "Stop", "hook": 0]), context(h, project: true))
            guard case .success(.hookTest(.claude, "Stop", "./check.sh", let source, _, true)) = result else {
                Issue.record("should propose: \(result)")
                return
            }
            #expect(source.hasSuffix("/.claude/settings.json") && !source.hasPrefix("~/.claude/settings.json"))
            func resolve(_ projects: [String], home: String? = nil) -> Result<DoctorProposalTools.Resolved, ToolRefusal> {
                DoctorProposalTools.resolve(
                    agent: .claude, event: "Stop", shown: "./check.sh", source: source, projectFile: true, home: home ?? h.home.path,
                    projects: projects)
            }
            #expect(resolve([h.path]) == .success(.init(command: "./check.sh", project: h.path)))
            #expect(resolve([]) == .failure(DoctorProposalTools.changed))
            #expect(resolve([h.path], home: "") == .failure(DoctorReadTools.noHome))
            // A user-scope proposal never reaches a project's file with the same name.
            #expect(DoctorProposalTools.resolve(
                agent: .claude, event: "Stop", shown: "./check.sh", source: source, projectFile: false, home: h.home.path,
                projects: [h.path]) == .failure(DoctorProposalTools.changed))
            // The click: trust taken back since the proposal refuses it.
            h.http.enqueue(.reply(Responses.toolUse(DoctorProposalTools.proposeHookTest, ["agent": "claude", "event": "Stop", "hook": 0])))
            #expect(await h.sendGlobal("why?", SupervisorContext(area: .doctor, projectPath: h.path, excerpt: "")) == [])
            await h.service.waitForRuns()
            let message = try #require(try SupervisorStore(store: h.store).globalThread().last)
            try projectHook(h, trusted: false)
            let processes = FakeHookProcesses()
            #expect(await click(h, message.id, processes, folder) == [.error(DoctorProposalTools.untrusted.reason)])
            try projectHook(h, trusted: true)
            h.http.enqueue(.reply(Responses.text("Read.")))
            #expect(await click(h, message.id, processes, folder) == [])
            #expect(processes.calls.map(\.args) == [["-c", "./check.sh"]])
        }
    }

    @Test func aSecretInTheCommandIsStoredRedactedAndTheRealCommandRuns() async throws {
        let hooks = #"{"hooks": {"Stop": [{"hooks": [{"command": "API_TOKEN=FAKEINLINE node ~/.codex/hooks/b.js"}]}]}}"#
        try await withDoctor(hooks: hooks) { h, folder in
            let message = try await proposed(h, ["agent": "codex", "event": "Stop", "hook": 0])
            guard case .hookTest(_, _, let command, _, _, false)? = message.action else { Issue.record("should propose"); return }
            #expect(command == ConfigRedactor.redact("API_TOKEN=FAKEINLINE node ~/.codex/hooks/b.js"))
            #expect(command.contains(ConfigRedactor.redacted))
            expectNoSecret(command)
            let processes = FakeHookProcesses()
            h.http.enqueue(.reply(Responses.text("Read.")))
            #expect(await click(h, message.id, processes, folder) == [])
            #expect(processes.calls.first?.args == ["-c", "API_TOKEN=FAKEINLINE node ~/.codex/hooks/b.js"])
            let thread = try SupervisorStore(store: h.store).globalThread()
            thread.forEach { expectNoSecret($0.body) }
            expectNoSecret(try #require(h.http.requests.last).text)
        }
    }

    @Test func twoHooksThatReadTheSameOnceRedactedAreNeverTested() async throws {
        let one = #"{"hooks": {"Stop": [{"hooks": [{"command": "API_TOKEN=FAKEONE x"}]}]}}"#
        let twins = #"{"hooks": {"Stop": [{"hooks": [{"command": "API_TOKEN=FAKEONE x"}, {"command": "API_TOKEN=FAKETWO x"}]}]}}"#
        try await withDoctor(hooks: twins) { h, _ in
            #expect(await propose(h, ["agent": "codex", "event": "Stop", "hook": 0]) == .failure(DoctorProposalTools.ambiguous))
        }
        try await withDoctor(hooks: one) { h, folder in
            let message = try await proposed(h, ["agent": "codex", "event": "Stop", "hook": 0])
            try writeHooks(twins, in: h)
            let processes = FakeHookProcesses()
            #expect(await click(h, message.id, processes, folder) == [.error(DoctorProposalTools.ambiguous.reason)])
            #expect(processes.calls.isEmpty)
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
                // No absolute path anywhere (a link planted under /tmp, a path inside a command
                // or a flag), no file URL, nothing of the home, nothing that climbs.
                (with(["sample": #"{"cwd": "/Users/someone/code", "a": "/Users/someone/code"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "/tmp/planted-link"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "/private/tmp/x"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"tool_input": {"command": "cat /etc/passwd"}}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "run --out=/Users/someone/x"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "file://x"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "FILE:x"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": ["~/notes"]}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": {"b": "$HOME/x"}}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "/tmp/../etc"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "../x"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": "x\"/y"}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"/etc": 1}"#]), DoctorProposalTools.badSample.reason),
                (with(["sample": #"{"a": {"/abs": 1}}"#]), DoctorProposalTools.badSample.reason),
            ]
            for (input, reason) in cases {
                #expect(await propose(h, input) == .failure(ToolRefusal(reason)), "\(input)")
            }
            // An escaped control character stays escaped: the card shows exactly what the hook reads.
            #expect(await propose(h, with(["sample": #"{"a": "\u001b[31m"}"#])) == .success(.hookTest(
                agent: .codex, event: "PostToolUse", command: "node ~/.codex/hooks/a.js", source: "~/.codex/hooks.json",
                sample: #"{"a":"\u001b[31m"}"#)))
            for fine in [#"{"cwd": "/anywhere/it/is/replaced", "f": "a.txt", "g": "./b/c", "n": 3, "t": true, "z": null, "u": "see https://example.com/x or http://example.com/y", "c": {"command": "cat notes.md"}}"#] {
                guard case .success = await propose(h, with(["sample": .string(fine)])) else { Issue.record("should take \(fine)"); return }
            }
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
            == "To reproduce a hook failure call propose_hook_test; the user runs it and you get the result. "
                + DoctorProposalTools.configChangeGuidance)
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
        let project = ThreadAction.hookTest(agent: .claude, event: "Stop", command: "c", source: "/p/.claude/settings.json", sample: "{}", projectFile: true)
        let projectData = try JSONEncoder().encode(project)
        #expect(String(decoding: projectData, as: UTF8.self).contains(#""projectFile":true"#))
        #expect(!String(decoding: data, as: UTF8.self).contains("projectFile"))
        #expect(try JSONDecoder().decode(ThreadAction.self, from: projectData) == project)
        // The proof signs the content: another command, sample, file or scope is another statement.
        func statement(command: String = "c", sample: String = "{}", source: String = "s", projectFile: Bool = false) -> PresenceStatement {
            .hookTest(messageId: Self.messageId, agent: .codex, event: "Stop", source: source, command: command, sample: sample, projectFile: projectFile)
        }
        let base = statement()
        for other in [statement(command: "d"), statement(sample: "{ }"), statement(source: "t"), statement(projectFile: true)] {
            #expect(other != base)
        }
        let hash = PresenceStatement.hash(["codex", "Stop", "s", "c", "{}", "user"].joined(separator: "\u{0}"))
        #expect(base == .hookTest(messageId: Self.messageId, detailHash: hash))
        #expect(base.message(signedAt: Date(timeIntervalSince1970: 7))
            == Data("mc-presence-1|hook-test|\(Self.messageId.uuidString.lowercased())|\(hash)|7".utf8))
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
            #expect(seen.call.stdin == HookTestRunner.stdin(sample, in: seen.call.cwd))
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
            // Subscribers heard the proposal again, marked as run, before the result.
            let heard = recorder.messages.compactMap(\.threadValue)
            let marked = try #require(heard.firstIndex { $0.id == message.id && $0.started != nil })
            #expect(marked < (heard.firstIndex { $0.id == result.id } ?? -1))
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
        #expect(body.contains("killed after \(HookTestLimits.timeoutSeconds) s (timed out)") && body.hasSuffix("```"))
        let none = HookTestRunner.Result(status: nil, timedOut: false, seconds: 0, stdout: "", stderr: "", verdict: "v")
        #expect(SupervisorService.resultBody(none, of: spec).contains("did not run\nVerdict: v\n\nstdout:\n(nothing)\n\nstderr:\n(nothing)"))
        #expect(SupervisorService.block("a\n") == "```\na\n```")
        #expect(SupervisorService.ending(HookTestRunner.Result(status: 1, timedOut: false, seconds: 0.5, stdout: "", stderr: "", verdict: ""))
            == "exit 1 · 0.50 s")
    }

    @Test func aStoreThatFailsStopsTheTestOrItsResultAndSaysSo() async throws {
        try await withDoctor { h, folder in
            let message = try await proposed(h)
            let processes = FakeHookProcesses()
            let db = h.store.rawDatabase
            // The run cannot be recorded: nothing runs.
            try db.execute("CREATE TRIGGER no_runs BEFORE INSERT ON supervisor_proposal_starts BEGIN SELECT RAISE(ABORT, 'full'); END")
            #expect(await click(h, message.id, processes, folder) == [.error(HostErrorText.storeFailure)])
            #expect(processes.calls.isEmpty)
            try db.execute("DROP TRIGGER no_runs")
            // The result cannot be posted: it ran once, and that is said.
            try db.execute("CREATE TRIGGER no_posts BEFORE INSERT ON supervisor_messages BEGIN SELECT RAISE(ABORT, 'full'); END")
            #expect(await click(h, message.id, processes, folder) == [.error(HostErrorText.storeFailure)])
            #expect(processes.calls.count == 1)
            try db.execute("DROP TRIGGER no_posts")
            // What ran cannot be read: refused, nothing runs again.
            try GrantRefusalTests.breakTable("supervisor_proposal_starts", in: h.store)
            #expect(await click(h, message.id, processes, folder) == [.error(HostErrorText.storeFailure)])
            #expect(processes.calls.count == 1)
        }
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
            let processes = FakeHookProcesses()
            let engine = HostEngine(
                store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
                tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
                notifier: nil, paths: harness.paths, config: harness.config, clock: { harness.clock.now }, supervisor: h.service, gitTools: .none, hookProcesses: processes, git: .none(hostRoot: harness.paths.root), review: .none,
                agentEnvironment: { ["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "never-passed-on"] })
            let laptop = LaptopKey()
            let client = ClientOutbox()
            client.setFeatures(ClientFeature.current)
            client.setPresence(.remote(key: laptop.raw))
            #expect(await engine.handle(.runHookTest(messageId: message.id), client: client) == [.error(PresenceGate.Refusal.missing.message)])
            guard case .hookTest(let agent, let event, let command, let source, let sample, let projectFile)? = message.action else {
                Issue.record("should propose")
                return
            }
            func statement(command shown: String = command, id: UUID = message.id) -> PresenceStatement {
                .hookTest(messageId: id, agent: agent, event: event, source: source, command: shown, sample: sample, projectFile: projectFile)
            }
            // A proof for another message, or for other content than the host stored, fits nothing.
            for wrong in [statement(id: UUID()), statement(command: "rm -rf ~"), .hookTest(messageId: message.id, detailHash: "")] {
                let other = try laptop.proof(wrong, at: harness.clock.now)
                #expect(await engine.handle(.runHookTest(messageId: message.id, proof: other), client: client)
                    == [.error(PresenceGate.Refusal.invalid.message)])
            }
            // A message that holds no test: no proof fits it.
            let unknown = UUID()
            #expect(await engine.handle(.runHookTest(messageId: unknown, proof: try laptop.proof(statement(id: unknown), at: harness.clock.now)),
                                        client: client) == [.error(PresenceGate.Refusal.invalid.message)])
            #expect(processes.calls.isEmpty)
            h.http.enqueue(.reply(Responses.text("Read it.")))
            let proof = try laptop.proof(statement(), at: harness.clock.now)
            #expect(await engine.handle(.runHookTest(messageId: message.id, proof: proof), client: client) == [])
            await h.service.waitForRuns()
            let call = try #require(processes.calls.first)
            #expect(call.environment == ["PATH": "/usr/bin:/bin"])
            #expect(call.cwd.deletingLastPathComponent().path == harness.paths.hookTestsDir.path)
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
