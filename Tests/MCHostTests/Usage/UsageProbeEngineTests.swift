import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// USG1: when the host reads an agent's usage itself, and with what. Codex is read while idle,
/// with its hooks off; Claude only on the user's click. Scripted agents only.
@Suite(.timeLimit(.minutes(1))) struct UsageProbeEngineTests {
    typealias S = CodexStep

    static var scripts: [String: AgentScript] {
        ["codex": AgentScript(steps: UsageProbeTests.codexSteps()), "claude": AgentScript(steps: UsageProbeTests.claudeSteps)]
    }

    /// The app's environment holds what no probe may pass on.
    static let keys = [
        "OPENAI_API_KEY": "sk-never", "CODEX_API_KEY": "never", "CODEX_HOME": "/elsewhere", "ANTHROPIC_API_KEY": "never",
        "CLAUDE_CODE_ENTRYPOINT": "x", "CLAUDE_CONFIG_DIR": "/kept",
    ]

    static func harness(
        scripts: [String: AgentScript] = scripts, codexInstalled: Bool = true
    ) throws -> (LifecycleHarness, Recorder) {
        let (runtime, recorder) = ScriptedRuntime.runtime(scripts: scripts, clock: { Date() })
        let h = try LifecycleHarness(codexInstalled: codexInstalled, runtime: runtime, environment: keys)
        return (h, recorder)
    }

    static func specs(_ recorder: Recorder, _ name: String) -> [TransportSpec] {
        recorder.transportSpecs.filter { $0.executable.lastPathComponent == name }
    }

    /// Run in a new folder of its own under Octopod's probe folder, never the home, removed
    /// afterwards, with the keys gone.
    static func expectScrubbed(_ spec: TransportSpec, in parent: URL) {
        #expect(spec.workingDirectory.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path)
        #expect(spec.workingDirectory.lastPathComponent.hasPrefix("probe-"))
        #expect(!FileManager.default.fileExists(atPath: spec.workingDirectory.path))
        for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_HOME", "ANTHROPIC_API_KEY", "CLAUDE_CODE_ENTRYPOINT"] {
            #expect(spec.environment[key] == nil, "\(key)")
        }
        for key in HostEngine.noLaunchEnvironment {
            #expect(spec.environment[key] == "/usr/bin/true", "\(key)")
        }
    }

    // MARK: Codex while idle

    @Test func onlyCodexIsReadWhileIdleWithItsHooksOffAndOnlyWithAClient() async throws {
        let (h, recorder) = try Self.harness()
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        await h.engine.usageProbeTick()
        #expect(recorder.transportSpecs.isEmpty)
        let reader = StreamRecorder(await h.engine.subscribe(from: nil, features: [.agentUsage]))
        await h.engine.usageProbeTick()
        #expect(await eventually { AgentUsageEngineTests.reports(reader).last?.map(\.agent) == [.codex] })
        #expect(AgentUsageEngineTests.reports(reader).last?.first?.windows.map(\.usedPercent) == [12, 40])
        // Codex's reading also reaches the health sample, which older clients read.
        #expect(await h.engine.codexLimits()?.secondary?.usedPercent == 40)
        let codex = try #require(Self.specs(recorder, "codex").first)
        #expect(codex.executable.path == h.codex)
        #expect(codex.arguments == ["app-server", "--disable", "hooks", "-c", "check_for_update_on_startup=false"])
        Self.expectScrubbed(codex, in: h.paths.usageProbeDir)
        // Claude is never started by itself, however long it waits.
        for _ in 0..<4 {
            h.clock.advance(by: 10 * 60)
            await h.engine.usageProbeTick()
            #expect(await eventually { await h.engine.usageProbing.isEmpty })
        }
        #expect(Self.specs(recorder, "claude").isEmpty)
        reader.cancel()
    }

    @Test func codexIsReadAgainOnlyOnceItsIntervalHasPassed() async throws {
        let (h, recorder) = try Self.harness()
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        let client = await h.subscribe()
        await h.engine.usageProbeTick()
        #expect(await eventually { Self.specs(recorder, "codex").count == 1 })
        #expect(await eventually { await h.engine.usageProbing.isEmpty })
        await h.engine.usageProbeTick()
        h.clock.advance(by: HostEngine.codexProbeInterval - 1)
        await h.engine.usageProbeTick()
        #expect(Self.specs(recorder, "codex").count == 1)
        h.clock.advance(by: 2)
        await h.engine.usageProbeTick()
        #expect(await eventually { Self.specs(recorder, "codex").count == 2 })
        client.cancel()
    }

    @Test func aCodexProbeThatFailsReadsNothingAndWaitsItsInterval() async throws {
        let (h, recorder) = try Self.harness(scripts: ["codex": AgentScript(steps: UsageProbeTests.codexSteps(answer: S.error(-1, "no")))])
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        let client = await h.subscribe()
        await h.engine.usageProbeTick()
        #expect(await eventually { recorder.transportSpecs.count == 1 })
        #expect(await eventually { await h.engine.usageProbing.isEmpty })
        #expect(await h.engine.agentUsageReport().isEmpty)
        await h.engine.usageProbeTick()
        #expect(recorder.transportSpecs.count == 1)
        client.cancel()
    }

    @Test func codexNotInstalledOrNotProbedYetIsNotAsked() async throws {
        let (h, recorder) = try Self.harness(codexInstalled: false)
        defer { h.cleanup() }
        let client = await h.subscribe()
        await h.engine.usageProbeTick()
        #expect(await eventually { await h.engine.usageProbing.isEmpty })
        _ = await h.engine.handle(.listAgents)
        h.clock.advance(by: HostEngine.codexProbeInterval + 1)
        await h.engine.usageProbeTick()
        #expect(await eventually { await h.engine.usageProbing.isEmpty })
        #expect(recorder.transportSpecs.isEmpty)
        client.cancel()
    }

    @Test func codexWhoseSessionRunsReportsItselfAndIsNotProbed() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        #expect(await h.engine.codexProbeDue())
        // Not while one runs, nor while a reading is fresh.
        await h.engine.markProbing(.codex)
        #expect(await !h.engine.codexProbeDue())
        await h.engine.unmarkProbing(.codex)
        let now = h.clock.now
        let fresh = try #require(UsageWindow(usedPercent: 5, resetsAt: nil, windowMinutes: 300, observedAt: now))
        await h.engine.limitsProbed(AgentLimits(windows: [fresh], rejected: false, observedAt: now), agent: .codex)
        #expect(await !h.engine.codexProbeDue())
        h.clock.advance(by: HostEngine.codexProbeInterval)
        #expect(await h.engine.codexProbeDue())
        _ = try await h.start(agent: .codex)
        #expect(await h.engine.agentRuns(.codex))
        #expect(await !h.engine.codexProbeDue())
        // An engine without agent management probes nothing, client or not.
        let client = await h.subscribe()
        await h.engine.usageProbeTick()
        #expect(await h.engine.usageProbing.isEmpty)
        #expect(await h.engine.handle(.refreshUsage(agent: .claude)) == [.error("agent management not available")])
        client.cancel()
    }

    // MARK: On the user's click

    @Test func claudeIsReadOnlyOnAClickAtMostOnceAMinute() async throws {
        let (h, recorder) = try Self.harness()
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        let replies = await h.engine.handle(.refreshUsage(agent: .claude))
        guard case .agentUsage(let report)? = replies.first else { Issue.record("no report: \(replies)"); return }
        #expect(report.map(\.agent) == [.claude])
        #expect(report.first?.windows.map(\.usedPercent) == [37, 12])
        let claude = try #require(Self.specs(recorder, "claude").first)
        #expect(claude.executable.path == Fake.claude)
        #expect(claude.arguments == ClaudeUsageProbe.arguments)
        Self.expectScrubbed(claude, in: h.paths.usageProbeDir)
        // The user's own Claude config folder is kept, as for a session.
        #expect(claude.environment["CLAUDE_CONFIG_DIR"] == "/kept")
        // Again within the minute: refused, nothing started.
        h.clock.advance(by: HostEngine.usageRefreshEvery - 1)
        #expect(await h.engine.handle(.refreshUsage(agent: .claude)) == [.error(HostEngine.usageRefreshTooSoon)])
        #expect(Self.specs(recorder, "claude").count == 1)
        h.clock.advance(by: 2)
        _ = await h.engine.handle(.refreshUsage(agent: .claude))
        #expect(Self.specs(recorder, "claude").count == 2)
        // Codex is refreshed the same way, apart from Claude's minute.
        _ = await h.engine.handle(.refreshUsage(agent: .codex))
        #expect(Self.specs(recorder, "codex").count == 1)
    }

    @Test func aRefreshSaysWhyItReadNothing() async throws {
        let (h, _) = try Self.harness(scripts: ["claude": AgentScript(steps: [.exit(1, stderr: "")])], codexInstalled: false)
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        #expect(await h.engine.handle(.refreshUsage(agent: .codex)) == [.error("Codex is not installed or not signed in.")])
        #expect(await h.engine.handle(.refreshUsage(agent: .claude))
            == [.error("Claude's usage could not be read. The Studio's log says why.")])
        #expect(await h.engine.handle(.refreshUsage(agent: .unknown)) == [.error("unknown agent")])
        // While Codex's own check runs, a refresh gets what is known now; the check's result follows.
        await h.engine.markProbing(.codex)
        h.clock.advance(by: HostEngine.usageRefreshEvery + 1)
        #expect(await h.engine.handle(.refreshUsage(agent: .codex)) == [.agentUsage([])])
    }

    /// What is planted in the probes' folder is never a probe's working folder: each probe gets
    /// a new empty one, and no two share one.
    @Test func eachProbeRunsInAFreshEmptyFolder() async throws {
        let (h, recorder) = try Self.harness()
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        let planted = h.paths.usageProbeDir.appendingPathComponent(".claude")
        try HostPaths.secureDirectory(h.paths.usageProbeDir.path)
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)
        try Data(#"{"hooks":{}}"#.utf8).write(to: planted.appendingPathComponent("settings.json"))
        _ = await h.engine.handle(.refreshUsage(agent: .claude))
        _ = await h.engine.handle(.refreshUsage(agent: .codex))
        let folders = recorder.transportSpecs.map(\.workingDirectory)
        #expect(folders.count == 2 && Set(folders).count == 2)
        for folder in folders {
            #expect(folder.standardizedFileURL != h.paths.usageProbeDir.standardizedFileURL)
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
        // The planted file is left as it was, unused.
        #expect(FileManager.default.fileExists(atPath: planted.appendingPathComponent("settings.json").path))
    }

    /// The probes' folder must be Octopod's own: anything else there is refused, nothing runs.
    @Test func aProbeFolderThatIsNotOctopodsOwnStopsTheCheck() async throws {
        let (h, recorder) = try Self.harness()
        defer { h.cleanup() }
        _ = await h.engine.handle(.listAgents)
        try FileManager.default.createSymbolicLink(atPath: h.paths.usageProbeDir.path, withDestinationPath: h.home)
        #expect(await h.engine.handle(.refreshUsage(agent: .claude))
            == [.error("Claude's usage could not be read. The Studio's log says why.")])
        #expect(recorder.transportSpecs.isEmpty)
    }

    @Test func aRefreshIsAnsweredInTheBackgroundAndNeedsTheFeature() {
        let message = ClientMessage.refreshUsage(agent: .claude)
        #expect(message.answersInBackground)
        #expect(message.requiredFeature == .agentUsage)
        #expect(!ClientMessage.watchHealth.answersInBackground)
    }
}

extension HostEngine {
    var usageProbing: Set<AgentKind> { usageState.probing }

    func markProbing(_ agent: AgentKind) {
        usageState.probing.insert(agent)
    }

    func unmarkProbing(_ agent: AgentKind) {
        usageState.probing.remove(agent)
    }
}
