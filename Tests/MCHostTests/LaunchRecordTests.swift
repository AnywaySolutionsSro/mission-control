import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct LaunchRecordTests {
    static let conversation = "7f3a2b1c-0d4e-4f5a-8b6c-1234567890ab"

    @Test(arguments: [conversation, "a", "019a-thread"])
    func safeIdsAreAccepted(_ id: String) {
        #expect(LaunchRecord.isSafeId(id))
    }

    @Test(arguments: ["", "-rf", "a b", "a;b", "é1", String(repeating: "a", count: 129), "a\n"])
    func unsafeIdsAreRefused(_ id: String) {
        #expect(!LaunchRecord.isSafeId(id))
    }

    @Test(arguments: ["opus", "opus[1m]", "gpt-5.5", "xhigh", "claude_x:1"])
    func safeOptionsAreAccepted(_ value: String) {
        #expect(LaunchRecord.isSafeOption(value))
    }

    @Test(arguments: ["", "-m", "a b", "x/y", String(repeating: "a", count: 65), "[1m]"])
    func unsafeOptionsAreRefused(_ value: String) {
        #expect(!LaunchRecord.isSafeOption(value))
    }

    @Test func argumentsAreBoundedAndPlain() {
        #expect(LaunchRecord.areSafeArguments([]))
        #expect(LaunchRecord.areSafeArguments(["-c", "hooks.x=\"a b\""]))
        #expect(!LaunchRecord.areSafeArguments([""]))
        #expect(!LaunchRecord.areSafeArguments(["a\u{7}"]))
        #expect(!LaunchRecord.areSafeArguments([String(repeating: "a", count: 1_025)]))
        #expect(!LaunchRecord.areSafeArguments(Array(repeating: "a", count: 33)))
    }

    @Test func anOlderSessionIsAssumedToBeClaudeInItsProject() {
        let session = SessionInfo(id: "s-1", name: "demo-s-1", projectPath: "/p/demo", status: .working, lastActivity: Date(), task: nil)
        let assumed = LaunchRecord.assumed(for: session)
        #expect(assumed == LaunchRecord(sessionId: "s-1", agent: .claude, conversationId: nil, workingDirectory: "/p/demo"))
        let bound = assumed.with(conversationId: "c-1")
        #expect(bound.conversationId == "c-1")
        #expect(bound.workingDirectory == "/p/demo")
    }

    // MARK: Store

    @Test func theStoreKeepsOneRecordPerSessionAndDropsItWithTheSession() throws {
        let store = try Store(path: ":memory:")
        #expect(try store.launchRecord(sessionId: "s-1") == nil)
        // The agent is the session's own.
        try store.upsert(SessionInfo(
            id: "s-1", name: "demo-s1", projectPath: "/p/demo", status: .idle, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil, agent: .codex))
        let record = LaunchRecord(
            sessionId: "s-1", agent: .codex, conversationId: Self.conversation, model: "gpt-5.5", effort: "high",
            workingDirectory: "/p/demo-wt")
        try store.saveLaunch(record)
        #expect(try store.launchRecord(sessionId: "s-1") == record)
        let replaced = record.with(conversationId: "other")
        try store.saveLaunch(replaced)
        #expect(try store.launchRecord(sessionId: "s-1") == replaced)
        try store.removeSession(id: "s-1")
        #expect(try store.launchRecord(sessionId: "s-1") == nil)
    }

    @Test func anUnknownAgentReadsAsUnknown() throws {
        let store = try Store(path: ":memory:")
        try store.upsert(SessionInfo(
            id: "s", name: "demo-s", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil))
        try store.rawDatabase.execute("UPDATE sessions SET agent = 'gemini' WHERE id = 's'")
        #expect(try store.launchRecord(sessionId: "s")?.agent == .unknown)
    }

    /// One row (the session's own), two views: the lifecycle's (`SessionLaunch`) and the recovery's.
    @Test func theLifecycleAndRecoveryShareOneRow() throws {
        let store = try Store(path: ":memory:")
        try store.upsert(SessionInfo(
            id: "s", name: "demo-s", projectPath: "/p/demo", status: .idle, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil))
        // Written by the lifecycle alone: the session ran in its project.
        try store.saveLaunch(SessionLaunch(sessionId: "s", conversationId: "c-1", model: "opus", launchedVersion: "2.1.0"))
        #expect(try store.launchRecord(sessionId: "s") == LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "c-1", model: "opus", workingDirectory: "/p/demo"))
        // Neither view overwrites what only the other knows.
        try store.saveLaunch(LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "c-2", model: "opus", effort: "high",
            workingDirectory: "/p/demo-wt", extraArguments: ["--add-dir", "/p/x"]))
        // Extra arguments are not stored: nothing passes any to a driven session.
        #expect(try store.launch(sessionId: "s") == SessionLaunch(
            sessionId: "s", conversationId: "c-2", model: "opus", effort: "high", launchedVersion: "2.1.0"))
        try store.saveLaunch(SessionLaunch(sessionId: "s", conversationId: "c-3", launchedVersion: "2.2.0"))
        #expect(try store.launchRecord(sessionId: "s") == LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "c-3", workingDirectory: "/p/demo-wt"))
        // A launch is its session's: it goes with the row.
        try store.rawDatabase.execute("DELETE FROM sessions")
        #expect(try store.launchRecord(sessionId: "s") == nil)
        #expect(try store.launch(sessionId: "s") == nil)
    }
}
