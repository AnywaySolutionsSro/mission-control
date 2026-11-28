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
            workingDirectory: "/p/demo-wt", extraArguments: ["-c", "hooks.a=1"])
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
        try store.rawDatabase.execute("INSERT INTO session_launch (session_id) VALUES ('s')")
        #expect(try store.launchRecord(sessionId: "s")?.agent == .unknown)
    }

    /// One row, two views: the lifecycle's (`SessionLaunch`) and the recovery's.
    @Test func theLifecycleAndRecoveryShareOneRow() throws {
        let store = try Store(path: ":memory:")
        try store.upsert(SessionInfo(
            id: "s", name: "demo-s", projectPath: "/p/demo", status: .idle, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil))
        // Written by the lifecycle alone: the session ran in its project, with no extra arguments.
        try store.saveLaunch(SessionLaunch(sessionId: "s", conversationId: "c-1", model: "opus", launchedVersion: "2.1.0"))
        #expect(try store.launchRecord(sessionId: "s") == LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "c-1", model: "opus", workingDirectory: "/p/demo"))
        // Neither view overwrites what only the other knows.
        try store.saveLaunch(LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "c-2", model: "opus", effort: "high",
            workingDirectory: "/p/demo-wt", extraArguments: ["--add-dir", "/p/x"]))
        #expect(try store.launch(sessionId: "s") == SessionLaunch(
            sessionId: "s", conversationId: "c-2", model: "opus", effort: "high", launchedVersion: "2.1.0"))
        try store.saveLaunch(SessionLaunch(sessionId: "s", conversationId: "c-3", launchedVersion: "2.2.0"))
        #expect(try store.launchRecord(sessionId: "s") == LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "c-3", workingDirectory: "/p/demo-wt",
            extraArguments: ["--add-dir", "/p/x"]))
        // A launch row whose session is gone still reads, as Claude with no folder.
        try store.rawDatabase.execute("DELETE FROM sessions")
        #expect(try store.launchRecord(sessionId: "s")?.agent == .claude)
        try store.rawDatabase.execute("UPDATE session_launch SET working_directory = NULL")
        #expect(try store.launchRecord(sessionId: "s")?.workingDirectory == "")
    }

    @Test func undecodableArgumentsAreCorrupt() throws {
        let store = try Store(path: ":memory:")
        try store.rawDatabase.execute(
            "INSERT INTO session_launch (session_id, working_directory, extra_arguments) VALUES ('s', '/p', 'not json')")
        #expect(throws: StoreError.corrupt("launch arguments of s cannot be decoded")) { try store.launchRecord(sessionId: "s") }
    }

    // MARK: Commands

    static let settings = URL(fileURLWithPath: "/h/settings/s-1.json")

    func record(
        _ agent: AgentKind = .claude, conversation: String? = conversation, model: String? = nil,
        effort: String? = nil, extra: [String] = []
    ) -> LaunchRecord {
        LaunchRecord(
            sessionId: "s-1", agent: agent, conversationId: conversation, model: model, effort: effort,
            workingDirectory: "/p", extraArguments: extra)
    }

    static let hook = URL(fileURLWithPath: "/h/bin/mc-hook")

    func command(
        _ record: LaunchRecord, mode: PermissionMode = .rules, codexPath: String? = "/c/codex", hook: URL = hook
    ) throws -> [String] {
        try ResumeCommand.arguments(
            for: record, mode: mode, tools: .init(claudePath: "/c/claude", codexPath: codexPath, hookBinary: hook),
            settings: { Self.settings })
    }

    @Test func claudeResumesWithItsSettingsModeModelAndEffort() throws {
        #expect(try command(record(model: "opus", effort: "xhigh", extra: ["--add-dir", "/x"]), mode: .acceptEdits) == [
            "/c/claude", "--resume", Self.conversation, "--settings", Self.settings.path,
            "--permission-mode", "acceptEdits", "--model", "opus", "--effort", "xhigh", "--add-dir", "/x",
        ])
        #expect(try command(record()) == [
            "/c/claude", "--resume", Self.conversation, "--settings", Self.settings.path, "--permission-mode", "default",
        ])
    }

    @Test func codexResumesItsThreadWithEveryOverrideAgain() throws {
        // The session's own launch command line (C2), in the folder it ran in, after
        // `resume <thread>`; then the lifecycle's model, effort and update-check flags (L1).
        let hooks = try CodexCommand.hookOverrides(hookBinary: Self.hook)
        #expect(try command(record(.codex, model: "gpt-5.5", effort: "high", extra: ["--add-dir", "/x"])) == [
            "/c/codex", "resume", Self.conversation, "--cd", "/p", "--sandbox", "workspace-write",
            "--ask-for-approval", "on-request", "--no-alt-screen",
        ] + hooks + [
            "-m", "gpt-5.5", "-c", "model_reasoning_effort=\"high\"", "-c", "check_for_update_on_startup=false",
            "--add-dir", "/x",
        ])
        #expect(try command(record(.codex), mode: .bypass) == [
            "/c/codex", "resume", Self.conversation, "--cd", "/p", "--sandbox", "workspace-write",
            "--ask-for-approval", "never", "--no-alt-screen",
        ] + hooks + ["-c", "check_for_update_on_startup=false"])
    }

    @Test func codexCannotResumeWithoutItsExecutableOrAUsableHook() {
        #expect(throws: ResumeError.agentMissing) { try command(record(.codex), codexPath: nil) }
        #expect(ResumeError.agentMissing.message == "the session’s agent is not installed")
        #expect(throws: CodexCommandError.self) {
            try command(record(.codex), hook: URL(string: "bin/mc-hook")!)
        }
    }

    @Test func unsafeOrIncompleteLaunchesAreRefused() {
        #expect(throws: ResumeError.noConversation) { try command(record(conversation: nil)) }
        #expect(throws: ResumeError.invalidLaunch) { try command(record(conversation: "--dangerously")) }
        #expect(throws: ResumeError.invalidLaunch) { try command(record(model: "-x")) }
        #expect(throws: ResumeError.invalidLaunch) { try command(record(effort: "a b")) }
        #expect(throws: ResumeError.invalidLaunch) { try command(record(extra: ["a\u{0}"])) }
        #expect(throws: ResumeError.unsupportedAgent) { try command(record(.unknown)) }
    }

    @Test func errorsHaveMessages() {
        #expect(ResumeError.noConversation.message == "no conversation to resume")
        #expect(ResumeError.invalidLaunch.message == "the session’s launch settings are invalid")
        #expect(ResumeError.unsupportedAgent.message == "this agent cannot be resumed")
    }
}
