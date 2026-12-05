import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// CDX1: reading Codex's trust of a folder, and asking Codex itself to record it, on a
/// short-lived app-server. Scripted processes only; nothing real is started and no config is
/// written by Octopod.
@Suite(.timeLimit(.minutes(1))) struct CodexTrustProbeTests {
    typealias S = CodexStep
    static let cwd = "/work/demo"
    static let elapsed: @Sendable (Duration) async throws -> Void = { _ in }

    static func trustRead(_ level: String?) -> JSONValue {
        CodexHarness.trustRead(level.map { [cwd: $0] } ?? [:])
    }

    static let greeting: [AgentScript.Step] = [
        S.expect("initialize"), S.reply(["userAgent": "octopod/0.172.0"]), .expect(["method": "initialized"], capture: [:]),
    ]
    static let subscription: [AgentScript.Step] = [
        S.expect("account/read"), S.reply(["account": ["type": "chatgpt"], "requiresOpenaiAuth": true]),
    ]
    static let threadStarted: [AgentScript.Step] = [
        S.expect("thread/start"),
        S.reply(["thread": ["id": "00000000-0000-4000-8000-000000000009"], "model": "m", "sandbox": ["type": "workspaceWrite"]]),
    ]

    static func run(
        _ steps: [AgentScript.Step], record: Bool, startFailure: TransportFailure? = nil
    ) async -> (Result<Bool, UsageProbeFailure>, ScriptedTransport) {
        let transport = ScriptedTransport(AgentScript(steps: steps), startFailure: startFailure, recordsIssues: false)
        let result = record
            ? (await CodexTrustProbe.record(transport: transport, cwd: cwd)).map(\.trusted)
            : await CodexTrustProbe.read(transport: transport, cwd: cwd)
        return (result, transport)
    }

    // MARK: Read

    @Test func aReadAsksOnlyForTheConfigWithItsLayersAndStops() async throws {
        for (level, trusted) in [("trusted", true), ("untrusted", false), (nil, false)] as [(String?, Bool)] {
            let (result, transport) = await Self.run(Self.greeting + [S.expect("config/read"), S.reply(Self.trustRead(level))], record: false)
            #expect(try result.get() == trusted, "\(level ?? "none")")
            #expect(transport.written.map { $0["method"]?.stringValue } == ["initialize", "initialized", "config/read"])
            #expect(transport.written[2]["params"] == ["cwd": .string(Self.cwd), "includeLayers": true])
            #expect(transport.stopCalls == 1)
        }
    }

    /// The same rule a session loads a writable thread by (`CodexTrust.recordsTrust`): a
    /// project layer's say, or a parent's entry, is not the folder's own trust.
    @Test func onlyTheUsersOwnEntryForTheFolderItselfCounts() async throws {
        let project = CodexHarness.trustRead([Self.cwd: "trusted"], layer: "project")
        let parent = CodexHarness.trustRead(["/work": "trusted"])
        for answer in [project, parent, ["config": ["projects": .null]], ["other": 1]] as [JSONValue] {
            let (result, _) = await Self.run(Self.greeting + [S.expect("config/read"), S.reply(answer)], record: false)
            #expect(try result.get() == false)
        }
    }

    @Test func aReadFailsClosed() async {
        let cases: [([AgentScript.Step], UsageProbeFailure)] = [
            ([S.expect("initialize"), S.reply(["userAgent": "octopod/0.99.0"])], .unsupported),
            ([S.expect("initialize"), S.reply([:])], .unsupported),
            (Self.greeting + [S.expect("config/read"), S.error(-32_600, "no")], .refused),
            ([S.expect("initialize"), .exit(1, stderr: "")], .ended),
        ]
        for (steps, failure) in cases {
            let (result, transport) = await Self.run(steps, record: false)
            #expect(result == .failure(failure))
            #expect(transport.stopCalls == 1)
        }
        let (spawn, _) = await Self.run([], record: false, startFailure: .spawnFailed(errno: 2))
        #expect(spawn == .failure(.spawn))
    }

    // MARK: Record

    /// Codex records the trust itself while it loads a writable thread (probes.md, case (b));
    /// the probe starts no turn and reads the trust back.
    @Test func recordingStartsOneWritableThreadAndReadsTheTrustBack() async throws {
        let steps = Self.greeting + Self.subscription + [S.expect("config/read"), S.reply(Self.trustRead(nil))]
            + Self.threadStarted + [S.expect("config/read"), S.reply(Self.trustRead("trusted"))]
        let (result, transport) = await Self.run(steps, record: true)
        #expect(try result.get())
        let methods = transport.written.map { $0["method"]?.stringValue }
        #expect(methods == ["initialize", "initialized", "account/read", "config/read", "thread/start", "config/read"])
        #expect(!methods.contains("turn/start"))
        let start = try #require(transport.written.first { $0["method"] == "thread/start" })
        #expect(start["params"] == [
            "cwd": .string(Self.cwd), "sandbox": "workspace-write", "approvalPolicy": "on-request",
            "config": ["features.hooks": false],
        ])
        #expect(transport.stopCalls == 1)
    }

    /// I3: any other `projects` entry that appeared or changed while the thread loaded is
    /// reported (a repository's top level, a link's target); entries that were already there
    /// as they are are not.
    @Test func anyOtherFolderCodexRecordedIsReported() async throws {
        let before = CodexHarness.trustRead(["/kept": "trusted", "/flipped": "untrusted"])
        let after = CodexHarness.trustRead(["/kept": "trusted", "/flipped": "trusted", "/work": "trusted", Self.cwd: "trusted"])
        let steps = Self.greeting + Self.subscription + [S.expect("config/read"), S.reply(before)]
            + Self.threadStarted + [S.expect("config/read"), S.reply(after)]
        let transport = ScriptedTransport(AgentScript(steps: steps), recordsIssues: false)
        let recording = try await CodexTrustProbe.record(transport: transport, cwd: Self.cwd).get()
        #expect(recording == TrustRecording(trusted: true, otherFolders: ["/flipped", "/work"]))
        // Many: capped, and cleaned for display.
        let many = Dictionary(uniqueKeysWithValues: (0..<20).map { ("/r\($0)\u{7}", JSONValue.object(["trust_level": "trusted"])) })
        let others = CodexTrustProbe.otherFolders(Self.cwd, before: [:], after: ["config": ["projects": .object(many)]])
        #expect(others.count == CodexTrustProbe.maxOtherFolders && others.allSatisfy { !$0.contains("\u{7}") })
    }

    @Test func aFolderAlreadyTrustedIsNotLoadedAgain() async throws {
        let steps = Self.greeting + Self.subscription + [S.expect("config/read"), S.reply(Self.trustRead("trusted"))]
        let (result, transport) = await Self.run(steps, record: true)
        #expect(try result.get())
        #expect(!transport.written.contains { $0["method"] == "thread/start" })
    }

    /// Codex loaded the thread and still records no trust: said as it is, never as trusted.
    @Test func aTrustCodexDidNotRecordIsUntrusted() async throws {
        let steps = Self.greeting + Self.subscription + [S.expect("config/read"), S.reply(Self.trustRead(nil))]
            + Self.threadStarted + [S.expect("config/read"), S.reply(Self.trustRead("untrusted"))]
        let (result, _) = await Self.run(steps, record: true)
        #expect(try result.get() == false)
    }

    @Test func recordingNeedsTheSubscriptionAndStopsBeforeAThreadOtherwise() async {
        let accounts: [JSONValue] = [["account": .null], ["account": ["type": "apiKey"]], ["other": 1]]
        for account in accounts {
            let (result, transport) = await Self.run(Self.greeting + [S.expect("account/read"), S.reply(account)], record: true)
            #expect(result == .failure(.notSubscription), "\(account)")
            #expect(!transport.written.contains { $0["method"] == "thread/start" })
            #expect(transport.stopCalls == 1)
        }
    }

    @Test func aRefusedThreadIsAFailure() async {
        let steps = Self.greeting + Self.subscription + [S.expect("config/read"), S.reply(Self.trustRead(nil))]
            + [S.expect("thread/start"), S.error(-32_600, "no")]
        let (result, _) = await Self.run(steps, record: true)
        #expect(result == .failure(.refused))
    }

    @Test func aFolderThatIsNotAPlainAbsolutePathIsNeverSent() async {
        for cwd in ["work/demo", "/work/../etc", "/work/demo/", "-x", "/work/\u{1B}[31m"] {
            let transport = ScriptedTransport(AgentScript(steps: []), recordsIssues: false)
            #expect(await CodexTrustProbe.record(transport: transport, cwd: cwd) == .failure(.unreadable), "\(cwd)")
            #expect(await CodexTrustProbe.read(transport: transport, cwd: cwd) == .failure(.unreadable), "\(cwd)")
            #expect(transport.written.isEmpty)
        }
    }

    @Test func aLineThatCannotBeEncodedIsNeverWritten() throws {
        #expect(throws: UsageProbeFailure.writeFailed) { try CodexTrustProbe.line(.result(id: .number(1), .number(.nan))) }
        #expect(try CodexTrustProbe.line(.initialized) == CodexTrustProbe.initializedLine)
    }

    /// Endless notifications use up the probe's line budget: it ends, never trusted.
    @Test func aFloodOfLinesEndsTheProbe() async {
        let noise = (0..<UsageProbeLines.maxLines).map { _ in S.note("warning", ["message": "x"]) }
        let (result, transport) = await Self.run([S.expect("initialize")] + noise, record: true)
        #expect(result == .failure(.tooMuchOutput))
        #expect(transport.stopCalls == 1)
    }

    @Test func aProbeThatNeverAnswersEndsAtItsTimeLimit() async {
        let transport = ScriptedTransport(AgentScript(steps: [S.expect("initialize")]), recordsIssues: false)
        let result = await CodexTrustProbe.record(transport: transport, cwd: Self.cwd, timeLimit: .seconds(20), sleep: Self.elapsed)
        #expect(result == .failure(.timedOut))
        #expect(transport.stopCalls == 1)
    }
}
