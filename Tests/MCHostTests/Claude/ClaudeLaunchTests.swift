import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C1: the `claude -p` stream-json launch line. Every value that reaches the argument array is
/// checked first; a launch that cannot be made safe is refused whole.
struct ClaudeLaunchTests {
    static let uuid = "00000000-0000-4000-8000-000000000001"
    static let message = "d0393293-1111-4222-8333-444455556666"
    static let claude = URL(fileURLWithPath: "/opt/claude/bin/claude")

    static func spec(
        conversation: AgentLaunchSpec.Conversation = .new(id: uuid), mode: PermissionMode = .rules,
        model: String? = nil, effort: String? = nil, directories: [String] = [], agent: AgentKind = .claude,
        environment: [String: String] = ["PATH": "/usr/bin:/bin"], executable: URL = claude,
        workingDirectory: URL = URL(fileURLWithPath: "/tmp/project")
    ) -> AgentLaunchSpec {
        AgentLaunchSpec(
            sessionId: "s1", agent: agent, executable: executable, workingDirectory: workingDirectory,
            conversation: conversation, mode: mode, model: model, effort: effort, extraDirectories: directories,
            folderTrusted: true, environment: environment)
    }

    /// Every mode with every kind of conversation and every option.
    static var allSpecs: [AgentLaunchSpec] {
        let conversations: [AgentLaunchSpec.Conversation] = [
            .new(id: uuid), .resume(id: uuid), .fork(id: uuid, at: nil), .fork(id: uuid, at: message),
        ]
        return PermissionMode.allCases.flatMap { mode in
            conversations.flatMap { conversation in
                [spec(conversation: conversation, mode: mode),
                 spec(conversation: conversation, mode: mode, model: "opus[1m]", effort: "xhigh", directories: ["/tmp/a"])]
            }
        }
    }

    static let base = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio",
    ]

    @Test func theMinimumVersionIsTheOneTheProtocolWasRecordedWith() {
        #expect(ClaudeLaunch.minimumVersion.description == "2.1.332")
    }

    @Test func everyModeHasItsClaudeName() {
        #expect(ClaudeLaunch.modeValue(.rules) == "default")
        #expect(ClaudeLaunch.modeValue(.acceptEdits) == "acceptEdits")
        #expect(ClaudeLaunch.modeValue(.plan) == "plan")
        #expect(ClaudeLaunch.modeValue(.bypass) == "bypassPermissions")
    }

    @Test func aNewRulesSessionLaunchesExactly() {
        let arguments = ClaudeLaunch.arguments(
            Self.spec(conversation: .new(id: Self.uuid), mode: .rules, model: "opus", effort: "high"))
        #expect(arguments == Self.base + [
            "--permission-mode", "default", "--session-id", Self.uuid, "--model", "opus", "--effort", "high",
        ])
    }

    /// §13: a bypass session starts with the mode alone. The allow flag is what would let the
    /// stream switch a session into bypass later, so no launch line ever carries it.
    @Test func aBypassSessionLaunchesWithTheModeAlone() {
        #expect(ClaudeLaunch.arguments(Self.spec(mode: .bypass)) == Self.base + [
            "--permission-mode", "bypassPermissions", "--session-id", Self.uuid,
        ])
    }

    @Test func noLaunchEverCarriesTheAllowFlag() {
        for spec in Self.allSpecs {
            let arguments = ClaudeLaunch.arguments(spec)
            #expect(!arguments.isEmpty)
            #expect(!arguments.contains("--allow-dangerously-skip-permissions"))
            #expect(!arguments.contains { $0.contains("dangerously") })
            let resume = ClaudeLaunch.terminalResume(
                executable: Self.claude.path, conversationId: Self.uuid, mode: spec.mode)
            #expect(!resume.contains { $0.contains("dangerously") })
        }
    }

    /// A session loads exactly what terminal `claude` loads: user and project settings, plugins,
    /// skills, agents, hooks (SessionStart above all), MCP servers and CLAUDE.md. No flag that
    /// trims any of them may appear.
    static let trimmingFlags = [
        "--bare", "--setting-sources", "--strict-mcp-config", "--disable-slash-commands", "--settings",
        "--mcp-config", "--plugin-dir", "--agents", "--system-prompt", "--system-prompt-file",
        "--no-session-persistence", "--tools", "--disallowed-tools", "--allowed-tools",
    ]

    @Test func noLaunchTrimsWhatTheTerminalLoads() {
        for spec in Self.allSpecs {
            let arguments = ClaudeLaunch.arguments(spec) + ClaudeLaunch.terminalResume(
                executable: Self.claude.path, conversationId: Self.uuid, mode: spec.mode)
            for flag in Self.trimmingFlags {
                #expect(!arguments.contains { $0 == flag || $0.hasPrefix(flag + "=") }, "\(flag)")
            }
        }
    }

    @Test func noLaunchEverSkipsPermissionsOrLoadsSettings() {
        for spec in Self.allSpecs {
            let arguments = ClaudeLaunch.arguments(spec)
            #expect(!arguments.contains("--dangerously-skip-permissions"))
            #expect(!arguments.contains("--settings"))
            #expect(!arguments.contains("--setting-sources"))
            #expect(!arguments.contains("--bare"))
            #expect(!arguments.contains("--include-hook-events"))
            #expect(arguments.contains("--permission-mode"))
        }
    }

    @Test func resumeAndForkUseTheConversationId() {
        let resume = ClaudeLaunch.arguments(Self.spec(conversation: .resume(id: Self.uuid)))
        #expect(Array(resume.suffix(2)) == ["--resume", Self.uuid])
        #expect(!resume.contains("--session-id"))
        let fork = ClaudeLaunch.arguments(Self.spec(conversation: .fork(id: Self.uuid, at: nil)))
        #expect(Array(fork.suffix(3)) == ["--resume", Self.uuid, "--fork-session"])
        let at = ClaudeLaunch.arguments(Self.spec(conversation: .fork(id: Self.uuid, at: Self.message)))
        #expect(Array(at.suffix(5)) == ["--resume", Self.uuid, "--fork-session", "--resume-session-at", Self.message])
    }

    @Test func extraFoldersAreAddedOneFlagEach() {
        let arguments = ClaudeLaunch.arguments(Self.spec(directories: ["/tmp/a", "/tmp/b c"]))
        #expect(Array(arguments.suffix(4)) == ["--add-dir", "/tmp/a", "--add-dir", "/tmp/b c"])
    }

    @Test(arguments: [
        AgentLaunchSpec.Conversation.new(id: "x; rm"), .new(id: "-p"), .new(id: "not-a-uuid"),
        .resume(id: "--settings"), .resume(id: ""), .resume(id: ".."), .resume(id: "--resume"), .resume(id: "-p"),
        .resume(id: "not-a-uuid"), .fork(id: "a b", at: nil), .fork(id: "not-a-uuid", at: nil),
        .fork(id: uuid, at: "--fork-session"), .fork(id: uuid, at: "x\ny"), .fork(id: uuid, at: "msg_1"),
    ])
    func aLaunchIdThatIsNotSafeIsRefused(_ conversation: AgentLaunchSpec.Conversation) {
        let spec = Self.spec(conversation: conversation)
        #expect(ClaudeLaunch.arguments(spec).isEmpty)
        #expect(throws: AgentFailure.self) { try ClaudeLaunch.transportSpec(spec) }
    }

    @Test func anUnsafeModelEffortOrFolderIsRefused() {
        let unsafe = [
            Self.spec(model: "--settings"), Self.spec(model: "opus x"), Self.spec(effort: "-high"),
            Self.spec(effort: String(repeating: "a", count: 200)), Self.spec(directories: ["relative/path"]),
            Self.spec(directories: ["/tmp/a\u{0}b"]), Self.spec(directories: ["/tmp/\n"]),
            Self.spec(directories: ["/tmp/a\tb"]), Self.spec(directories: ["/tmp/a\u{85}b"]),
            Self.spec(directories: ["/" + String(repeating: "a", count: 5_000)]),
            Self.spec(directories: Array(repeating: "/tmp/a", count: 65)),
        ]
        for spec in unsafe {
            #expect(ClaudeLaunch.arguments(spec).isEmpty)
        }
    }

    @Test func theTransportRunsTheExecutableInTheProjectWithAScrubbedEnvironment() throws {
        let environment = [
            "PATH": "/usr/bin", "HOME": "/Users/someone", "ANTHROPIC_API_KEY": "sk-secret", "CLAUDECODE": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli", "ANTHROPIC_BASE_URL": "https://example.invalid",
            "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work", "CLAUDE": "x", "MY_CLAUDE": "y",
            "ANTHROPIC_AUTH_TOKEN": "t",
        ]
        let spec = Self.spec(mode: .plan, environment: environment)
        let transport = try ClaudeLaunch.transportSpec(spec)
        #expect(transport.executable == Self.claude)
        #expect(transport.arguments == ClaudeLaunch.arguments(spec))
        #expect(transport.workingDirectory == URL(fileURLWithPath: "/tmp/project"))
        #expect(transport.environment == [
            "PATH": "/usr/bin", "HOME": "/Users/someone", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work",
            "MY_CLAUDE": "y",
        ])
    }

    @Test func aCodexSpecIsNotLaunchedAsClaude() {
        #expect(throws: AgentFailure.unsupported("not a Claude session")) {
            try ClaudeLaunch.transportSpec(Self.spec(agent: .codex))
        }
    }

    @Test func aRefusedLaunchNamesTheValue() {
        let cases: [(AgentLaunchSpec, String)] = [
            (Self.spec(conversation: .resume(id: "x; rm")), "unsafe conversation id: x; rm"),
            (Self.spec(conversation: .fork(id: Self.uuid, at: "msg_1")), "unsafe message id: msg_1"),
            (Self.spec(model: "--settings"), "unsafe model: --settings"),
            (Self.spec(effort: "-high"), "unsafe effort: -high"),
            (Self.spec(directories: ["/tmp/a\nb"]), "unsafe folder: /tmp/a b"),
            (Self.spec(directories: Array(repeating: "/tmp/a", count: 65)), "unsafe folder count: 65"),
            (Self.spec(executable: URL(string: "https://example.invalid/claude")!), "unsafe executable: /claude"),
            (Self.spec(workingDirectory: URL(string: "https://example.invalid/p")!), "unsafe working directory: /p"),
        ]
        for (spec, message) in cases {
            #expect(throws: AgentFailure.launchFailed(message)) { try ClaudeLaunch.transportSpec(spec) }
        }
        let long = String(repeating: "a", count: 300)
        #expect(throws: AgentFailure.launchFailed("unsafe folder: " + String(repeating: "a", count: 79) + "…")) {
            try ClaudeLaunch.transportSpec(Self.spec(directories: [long]))
        }
    }

    @Test func formatCharactersAreAllowedInAFolder() {
        let arguments = ClaudeLaunch.arguments(Self.spec(directories: ["/tmp/a\u{200B}b\u{200E}"]))
        #expect(Array(arguments.suffix(2)) == ["--add-dir", "/tmp/a\u{200B}b\u{200E}"])
    }

    @Test func theTerminalResumesTheSameConversationInTheSameMode() {
        #expect(ClaudeLaunch.terminalResume(executable: Self.claude.path, conversationId: Self.uuid, mode: .rules) == [
            Self.claude.path, "--resume", Self.uuid, "--permission-mode", "default",
        ])
        #expect(ClaudeLaunch.terminalResume(executable: Self.claude.path, conversationId: Self.uuid, mode: .bypass) == [
            Self.claude.path, "--resume", Self.uuid, "--permission-mode", "bypassPermissions",
        ])
    }

    @Test func theTerminalRefusesAnUnsafeIdOrExecutable() {
        #expect(ClaudeLaunch.terminalResume(executable: Self.claude.path, conversationId: "x; rm", mode: .rules).isEmpty)
        #expect(ClaudeLaunch.terminalResume(executable: Self.claude.path, conversationId: "not-a-uuid", mode: .rules).isEmpty)
        #expect(ClaudeLaunch.terminalResume(executable: "claude", conversationId: Self.uuid, mode: .rules).isEmpty)
        #expect(ClaudeLaunch.terminalResume(executable: "/bin/cl\naude", conversationId: Self.uuid, mode: .rules).isEmpty)
    }
}
