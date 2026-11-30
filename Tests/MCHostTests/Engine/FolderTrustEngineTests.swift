import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// CDX1: New session reads Codex's trust of a listed project, and **Trust this folder in
/// Codex** asks Codex itself to record it, on the user's click, on a short-lived app-server.
/// Scripted processes only; nothing real is started and no config file is touched.
@Suite(.timeLimit(.minutes(1)), .realProcesses) struct FolderTrustEngineTests {
    /// The hardened git with the real binary: the top-level check runs it (`gitPlace`).
    static let git = RealGitRunner.tools

    typealias S = CodexStep

    static func trustRead(_ path: String, _ level: String?) -> JSONValue {
        CodexHarness.trustRead(level.map { [path: $0] } ?? [:])
    }

    static func readSteps(_ path: String, _ level: String?) -> [AgentScript.Step] {
        CodexTrustProbeTests.greeting + [S.expect("config/read"), S.reply(trustRead(path, level))]
    }

    static func recordSteps(_ path: String, after level: String?) -> [AgentScript.Step] {
        CodexTrustProbeTests.greeting + CodexTrustProbeTests.subscription + [S.expect("config/read"), S.reply(trustRead(path, nil))]
            + CodexTrustProbeTests.threadStarted + [S.expect("config/read"), S.reply(trustRead(path, level))]
    }

    /// A lifecycle harness whose Codex processes replay `steps` (for `demo`'s path), with the
    /// home of the Studio set to the projects' parent so paths show as `~/…`.
    static func harness(
        _ steps: @escaping (String) -> [AgentScript.Step], codexInstalled: Bool = true, base: URL = LifecycleHarness.newBase(),
        gitTools: GitTools = git
    ) async throws -> (LifecycleHarness, Recorder) {
        let path = base.appendingPathComponent("projects/demo").path
        let (runtime, recorder) = ScriptedRuntime.runtime(scripts: ["codex": AgentScript(steps: steps(path))], clock: { Date() })
        let h = try LifecycleHarness(codexInstalled: codexInstalled, runtime: runtime, base: base, gitTools: gitTools)
        await h.engine.useProjectHome(URL(fileURLWithPath: h.projectPath).deletingLastPathComponent().path)
        _ = await h.engine.handle(.listAgents)
        return (h, recorder)
    }

    static func answer(_ replies: [ServerMessage]) -> FolderTrust? {
        guard case .folderTrust(let trust)? = replies.first, replies.count == 1 else { return nil }
        return trust
    }

    // MARK: Reading

    @Test func aReadAsksCodexOnAShortLivedProcessAndSaysWhatItRecords() async throws {
        for (level, state) in [("trusted", FolderTrust.State.trusted), ("untrusted", .untrusted), (nil, .untrusted)] as [(String?, FolderTrust.State)] {
            let (h, recorder) = try await Self.harness { Self.readSteps($0, level) }
            defer { h.cleanup() }
            let trust = try #require(Self.answer(await h.engine.handle(.readFolderTrust(agent: .codex, projectPath: h.projectPath))))
            #expect(trust == FolderTrust(agent: .codex, projectPath: h.projectPath, shownPath: "~/demo", state: state))
            let spec = try #require(UsageProbeEngineTests.specs(recorder, "codex").first)
            #expect(spec.arguments == HostEngine.codexProbeArguments)
            #expect(spec.workingDirectory.lastPathComponent == HostEngine.trustFolderName)
            #expect(!FileManager.default.fileExists(atPath: spec.workingDirectory.path))
            for key in HostEngine.noLaunchEnvironment {
                #expect(spec.environment[key] == "/usr/bin/true", "\(key)")
            }
            #expect(spec.environment["CODEX_HOME"] == nil && spec.environment["OPENAI_API_KEY"] == nil)
            #expect(!recorder.transports.contains { $0.written.contains { $0["method"] == "thread/start" } })
        }
    }

    @Test func onlyCodexAndOnlyAListedProjectAreAskedAbout() async throws {
        let (h, recorder) = try await Self.harness { Self.readSteps($0, "trusted") }
        defer { h.cleanup() }
        #expect(await h.engine.handle(.readFolderTrust(agent: .claude, projectPath: h.projectPath)) == [.error(HostEngine.trustAgentOnly)])
        for path in ["/tmp", h.projectPath + "/", h.projectPath + "/../demo", ""] {
            #expect(await h.engine.handle(.trustFolder(agent: .codex, projectPath: path)) == [.error(HostErrorText.unknownProject)])
        }
        #expect(recorder.transportSpecs.isEmpty)
    }

    @Test func aCodexThatCannotBeAskedSaysWhy() async throws {
        let (h, recorder) = try await Self.harness({ Self.readSteps($0, "trusted") }, codexInstalled: false)
        defer { h.cleanup() }
        let trust = try #require(Self.answer(await h.engine.handle(.readFolderTrust(agent: .codex, projectPath: h.projectPath))))
        #expect(trust.state == .unknown && trust.failure == HostEngine.trustUnavailable)
        #expect(recorder.transportSpecs.isEmpty)
        // A probe that fails says so in fixed words, never as trusted.
        let (refused, _) = try await Self.harness { _ in CodexTrustProbeTests.greeting + [S.expect("config/read"), S.error(-1, "no")] }
        defer { refused.cleanup() }
        let failed = try #require(Self.answer(await refused.engine.handle(.readFolderTrust(agent: .codex, projectPath: refused.projectPath))))
        #expect(failed.state == .unknown && failed.failure == HostEngine.trustFailed)
        let (refusing, _) = try await Self.harness { _ in CodexTrustProbeTests.greeting + [S.expect("account/read"), S.error(-1, "no")] }
        defer { refusing.cleanup() }
        let unrecorded = try #require(Self.answer(await refusing.engine.handle(.trustFolder(agent: .codex, projectPath: refusing.projectPath))))
        #expect(unrecorded.state == .unknown && unrecorded.failure == HostEngine.trustFailed)
        // A host without agent management asks nothing.
        let bare = try EngineHarness()
        defer { bare.cleanup() }
        #expect(await bare.engine.handle(.readFolderTrust(agent: .codex, projectPath: bare.projectPath))
            == [.error("agent management not available")])
    }

    /// The probes' folder must be Octopod's own: anything else there is refused, nothing runs.
    @Test func aProbeFolderThatIsNotOctopodsOwnStopsTheProbe() async throws {
        let (h, recorder) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { h.cleanup() }
        try? FileManager.default.removeItem(at: h.paths.usageProbeDir)
        try FileManager.default.createSymbolicLink(atPath: h.paths.usageProbeDir.path, withDestinationPath: h.home)
        let trust = try #require(Self.answer(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath))))
        #expect(trust.state == .unknown && trust.failure == HostEngine.trustFailed)
        #expect(recorder.transportSpecs.isEmpty)
    }

    @Test func probeFailuresReadAsTheUsersWords() {
        #expect(HostEngine.trustText(.unavailable) == HostEngine.trustUnavailable)
        #expect(HostEngine.trustText(.notSubscription) == HostEngine.trustNotSubscription)
        #expect(HostEngine.trustText(.unsupported) == HostEngine.trustUnsupported)
        for failure: UsageProbeFailure in [.spawn, .timedOut, .ended, .tooMuchOutput, .writeFailed, .refused, .unreadable] {
            #expect(HostEngine.trustText(failure) == HostEngine.trustFailed)
        }
    }

    @Test func aFolderWhosePathCannotBeShownIsNotAsked() async throws {
        // A listed project whose path holds a control character.
        let base = LifecycleHarness.newBase().appendingPathComponent("odd\u{7}name")
        let (h, recorder) = try await Self.harness({ Self.readSteps($0, "trusted") }, base: base)
        defer { h.cleanup() }
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        let trust = try #require(Self.answer(await h.engine.handle(.readFolderTrust(agent: .codex, projectPath: h.projectPath))))
        #expect(trust.state == .unknown && trust.failure == HostEngine.trustUnaskable)
        #expect(recorder.transportSpecs.isEmpty)
    }

    // MARK: Recording

    @Test func trustingAsksCodexToRecordItAndReadsItBack() async throws {
        let (h, recorder) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { h.cleanup() }
        let trust = try #require(Self.answer(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath))))
        #expect(trust.isTrusted && trust.failure == nil && trust.shownPath == "~/demo")
        // A temporary folder is no home folder: the confirmation names the folder in full.
        #expect(trust.confirmation == "Codex will record that it trusts \(h.projectPath).")
        let written = try #require(recorder.transports.first).written
        let start = try #require(written.first { $0["method"] == "thread/start" })
        #expect(start["params"]?["cwd"] == .string(h.projectPath))
        #expect(start["params"]?["sandbox"] == "workspace-write")
        #expect(!written.contains { $0["method"] == "turn/start" })
        // Octopod itself wrote nothing into a Codex home.
        #expect(!FileManager.default.fileExists(atPath: h.home + "/.codex/config.toml"))
    }

    @Test func aTrustCodexDidNotRecordIsSaid() async throws {
        let (h, _) = try await Self.harness { Self.recordSteps($0, after: nil) }
        defer { h.cleanup() }
        let trust = try #require(Self.answer(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath))))
        #expect(trust.state == .untrusted && trust.failure == HostEngine.trustNotRecorded)
    }

    /// From a laptop, Touch ID binds the trust to exactly this agent and folder.
    @Test func aLaptopProvesItsPresenceForExactlyThisFolder() async throws {
        let (h, recorder) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { h.cleanup() }
        let key = LaptopKey()
        let client = ClientOutbox()
        client.setPresence(.remote(key: key.raw))
        let ask = ClientMessage.trustFolder(agent: .codex, projectPath: h.projectPath)
        #expect(await h.engine.handle(ask, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        for wrong in [PresenceStatement.trustFolder(agent: .codex, path: h.projectPath + "x"), .start(projectPath: h.projectPath, mode: .bypass)] {
            let proof = try key.proof(wrong, at: h.clock.now)
            let refused = await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath, proof: proof), client: client)
            #expect(refused.count == 1 && refused.first?.errorText != nil)
        }
        #expect(recorder.transportSpecs.isEmpty)
        let right = try key.proof(.trustFolder(agent: .codex, path: h.projectPath), at: h.clock.now)
        let trust = Self.answer(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath, proof: right), client: client))
        #expect(trust?.isTrusted == true)
        // Reading needs no proof: it changes nothing.
        #expect(try await h.engine.presenceStatement(for: .readFolderTrust(agent: .codex, projectPath: h.projectPath)) == nil)
    }

    // MARK: One at a time (M1, M2)

    /// Two reads of one folder share one probe; a flood is refused, but a read never takes
    /// the last place, which is kept for the user's Trust.
    @Test func readsOfOneFolderShareAProbeAndTheLastPlaceIsTrusts() async throws {
        let slow: (String) -> [AgentScript.Step] = { path in
            CodexTrustProbeTests.greeting + [S.expect("config/read"), .send(["id": "${id}", "result": Self.trustRead(path, "trusted")], delayMs: 150)]
        }
        let (h, recorder) = try await Self.harness(slow)
        defer { h.cleanup() }
        let ask = ClientMessage.readFolderTrust(agent: .codex, projectPath: h.projectPath)
        async let first = h.engine.handle(ask)
        async let second = h.engine.handle(ask)
        let both = await [first, second]
        #expect(both.allSatisfy { Self.answer($0)?.isTrusted == true })
        #expect(recorder.transportSpecs.count == 1)
        #expect(await h.engine.trustWaiting == 0)
        await h.engine.fillTrustQueue(HostEngine.maxTrustWaiting - 1)
        #expect(await h.engine.handle(ask) == [.error(HostEngine.trustBusy)])
        await h.engine.fillTrustQueue(0)
        // The last place goes to the user's Trust.
        let (trusting, _) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { trusting.cleanup() }
        let trust = ClientMessage.trustFolder(agent: .codex, projectPath: trusting.projectPath)
        await trusting.engine.fillTrustQueue(HostEngine.maxTrustWaiting - 1)
        #expect(Self.answer(await trusting.engine.handle(trust))?.isTrusted == true)
        await trusting.engine.fillTrustQueue(HostEngine.maxTrustWaiting)
        #expect(await trusting.engine.handle(trust) == [.error(HostEngine.trustBusy)])
        await trusting.engine.fillTrustQueue(0)
    }

    /// A probe never starts while another one runs: each process is made only once every
    /// earlier one has been stopped.
    @Test func probesRunOneAtATime() async throws {
        let base = LifecycleHarness.newBase()
        let path = base.appendingPathComponent("projects/demo").path
        let made = ProbeLog()
        // Slow to answer: a second probe would be made meanwhile if they were not serialized.
        let record = CodexTrustProbeTests.greeting
            + [S.expect("account/read"), .send(["id": "${id}", "result": ["account": ["type": "chatgpt"]]], delayMs: 150)]
            + [S.expect("config/read"), S.reply(Self.trustRead(path, "trusted"))]
        var (runtime, _) = ScriptedRuntime.runtime(scripts: [:], clock: { Date() })
        runtime.makeTransport = { _ in made.next(steps: record) }
        let h = try LifecycleHarness(runtime: runtime, base: base, gitTools: Self.git)
        defer { h.cleanup() }
        _ = try GitRepo(at: URL(fileURLWithPath: h.projectPath))
        _ = await h.engine.handle(.listAgents)
        let ask = ClientMessage.trustFolder(agent: .codex, projectPath: h.projectPath)
        async let first = h.engine.handle(ask)
        async let second = h.engine.handle(ask)
        let both = await [first, second]
        #expect(both.allSatisfy { Self.answer($0)?.isTrusted == true }, "\(both)")
        #expect(made.count == 2)
        #expect(made.overlapped == false)
    }

    // MARK: Which folders Codex is asked to trust (I3, M3)

    @Test func aFolderInsideARepositoryIsNotAskedButItsTopLevelIs() async throws {
        let repo = try GitRepo()
        defer { repo.remove() }
        let (inside, insideRecorder) = try await Self.harness({ Self.recordSteps($0, after: "trusted") }, base: repo.url.appendingPathComponent("sub"))
        defer { inside.cleanup() }
        let refused = await inside.engine.handle(.trustFolder(agent: .codex, projectPath: inside.projectPath))
        #expect(refused.first?.errorText?.hasPrefix("This folder is inside the Git repository at ") == true, "\(refused)")
        #expect(insideRecorder.transportSpecs.isEmpty)
        let (top, _) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { top.cleanup() }
        _ = try GitRepo(at: URL(fileURLWithPath: top.projectPath))
        #expect(await top.engine.gitPlace(of: top.projectPath) == .topLevel)
        #expect(Self.answer(await top.engine.handle(.trustFolder(agent: .codex, projectPath: top.projectPath)))?.isTrusted == true)
    }

    @Test func aLinkedPathHomeOrSystemFolderIsNotAsked() async throws {
        let target = LifecycleHarness.newBase()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        let link = LifecycleHarness.newBase()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let (linked, recorder) = try await Self.harness({ Self.recordSteps($0, after: "trusted") }, base: link)
        defer { linked.cleanup() }
        #expect(await linked.engine.handle(.trustFolder(agent: .codex, projectPath: linked.projectPath)) == [.error(HostEngine.trustLinked)])
        // A path that does not resolve at all is no real path either.
        #expect(HostEngine.realPath(target.appendingPathComponent("gone").path) == nil)
        let (home, _) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { home.cleanup() }
        await home.engine.useProjectHome(home.projectPath)
        #expect(await home.engine.handle(.trustFolder(agent: .codex, projectPath: home.projectPath)) == [.error(HostEngine.trustPlace)])
        for system in ["/", "/usr/local/x", "/Users", home.projectPath + "/Library/x"] {
            await home.engine.useProjectHome(home.projectPath)
            #expect(await home.engine.recordingRefusal(system) == HostEngine.trustPlace, "\(system)")
        }
        #expect(recorder.transportSpecs.isEmpty)
    }

    @Test func gitThatCannotSayRefusesTheTrust() async throws {
        let (h, recorder) = try await Self.harness({ Self.recordSteps($0, after: "trusted") }, gitTools: .none)
        defer { h.cleanup() }
        #expect(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath)) == [.error(HostEngine.trustGitUnknown)])
        #expect(recorder.transportSpecs.isEmpty)
        #expect(await h.engine.gitPlace(of: h.projectPath) == .unknown)
        // Git refusing a checkout it cannot read is not "outside".
        let (fake, _) = try await Self.harness({ Self.recordSteps($0, after: "trusted") }, gitTools: .fake)
        defer { fake.cleanup() }
        #expect(await fake.engine.gitPlace(of: fake.projectPath) == .unknown)
    }

    @Test func anotherFolderCodexRecordedIsReported() async throws {
        let (h, _) = try await Self.harness { path in
            CodexTrustProbeTests.greeting + CodexTrustProbeTests.subscription + [S.expect("config/read"), S.reply(Self.trustRead(path, nil))]
                + CodexTrustProbeTests.threadStarted
                + [S.expect("config/read"), S.reply(CodexHarness.trustRead([path: "trusted", "/elsewhere": "trusted"]))]
        }
        defer { h.cleanup() }
        let trust = try #require(Self.answer(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath))))
        #expect(trust.isTrusted && trust.failure == HostEngine.trustOtherFoldersPrefix + "/elsewhere.")
    }

    // MARK: Lanes and callers (I1, M4)

    @Test func trustRequestsAreAnsweredInTheBackground() {
        #expect(ClientMessage.readFolderTrust(agent: .codex, projectPath: "/a").answersInBackground)
        #expect(ClientMessage.trustFolder(agent: .codex, projectPath: "/a").answersInBackground)
        #expect(!ClientMessage.interrupt(sessionId: "s").answersInBackground)
        #expect(!ClientMessage.sendText(sessionId: "s", text: "hi").answersInBackground)
    }

    /// The id-only entry answers artifact requests and nothing else: no other request skips
    /// the presence checks through it.
    @Test func theIdOnlyEntryAnswersOnlyArtifactRequests() async throws {
        let (h, recorder) = try await Self.harness { Self.recordSteps($0, after: "trusted") }
        defer { h.cleanup() }
        #expect(await h.engine.handle(.trustFolder(agent: .codex, projectPath: h.projectPath), client: UUID())
            == [.error(ControlServer.unsupportedMessage)])
        #expect(recorder.transportSpecs.isEmpty)
        #expect(await h.engine.handle(.listArtifacts(sessionId: "none"), client: UUID()) != [.error(ControlServer.unsupportedMessage)])
    }
}

/// The processes a test's runtime made, and whether one was made while another still ran.
final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [ScriptedTransport] = []
    private var sawOverlap = false

    func next(steps: [AgentScript.Step]) -> ScriptedTransport {
        lock.withLock {
            if made.contains(where: { $0.stopCalls == 0 }) { sawOverlap = true }
            let transport = ScriptedTransport(AgentScript(steps: steps), recordsIssues: false)
            made.append(transport)
            return transport
        }
    }

    var count: Int { lock.withLock { made.count } }
    var overlapped: Bool { lock.withLock { sawOverlap } }
}

extension HostEngine {
    func fillTrustQueue(_ waiting: Int) {
        trustQueue.waiting = waiting
    }

    var trustWaiting: Int { trustQueue.waiting }
}
