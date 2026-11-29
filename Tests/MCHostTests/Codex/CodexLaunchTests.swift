import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X1: one `codex app-server` per session, the user's hooks on unless the session turns them off, never a home of our own (spec §4.3), and
/// the mode table of spec §4.4 with the untrusted-folder cap of §7.3.
struct CodexLaunchTests {
    static func launchSpec(environment: [String: String] = ["PATH": "/usr/bin:/bin", "HOME": "/Users/x"]) -> AgentLaunchSpec {
        AgentLaunchSpec(
            sessionId: "s1", agent: .codex, executable: URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            workingDirectory: URL(fileURLWithPath: "/ws"), conversation: .new(id: "c1"), mode: .rules, model: nil,
            effort: nil, extraDirectories: [], folderTrusted: true, environment: environment)
    }

    /// Controller ruling (2026-11-29): the user's hooks run by default, as in their terminal.
    @Test func theLaunchLineKeepsTheUsersHooksAndNeverSetsAHome() {
        let spec = CodexLaunch.transportSpec(Self.launchSpec())
        #expect(spec.arguments == ["app-server", "-c", "check_for_update_on_startup=false"])
        #expect(!spec.arguments.contains("--disable"))
        #expect(spec.environment["CODEX_HOME"] == nil)
        #expect(spec.executable.path == "/opt/homebrew/bin/codex")
        #expect(spec.workingDirectory.path == "/ws")
        #expect(spec.environment == ["PATH": "/usr/bin:/bin", "HOME": "/Users/x"])
    }

    @Test func theHooksCanBeTurnedOff() {
        #expect(CodexLaunch.transportSpec(Self.launchSpec(), hooksEnabled: false).arguments
            == ["app-server", "--disable", "hooks", "-c", "check_for_update_on_startup=false"])
        #expect(CodexLaunch.transportSpec(Self.launchSpec(), hooksEnabled: true).arguments == CodexLaunch.arguments)
    }

    @Test func aHomeOrKeyThatSlippedThroughIsStillRemoved() {
        let spec = CodexLaunch.transportSpec(Self.launchSpec(environment: [
            "PATH": "/bin", "CODEX_HOME": "/tmp/evil", "OPENAI_API_KEY": "sk-x", "CODEX_API_KEY": "k",
        ]))
        #expect(spec.environment == ["PATH": "/bin"])
    }

    @Test func anUntrustedFolderIsReadOnlyInEveryMode() {
        for mode in PermissionMode.allCases {
            let p = CodexLaunch.policy(mode: mode, folderTrusted: false)
            #expect(p.threadSandbox == .readOnly); #expect(p.sandbox == .readOnly(network: false)); #expect(p.approval == .onRequest)
        }
        #expect(CodexLaunch.policy(mode: .plan, folderTrusted: false).collaboration.mode == "plan")
        #expect(CodexLaunch.policy(mode: .bypass, folderTrusted: false).collaboration.mode == "default")
    }

    @Test func trustedModesMapAsTheSpecSays() {
        #expect(CodexLaunch.policy(mode: .bypass, folderTrusted: true).approval == .never)
        #expect(CodexLaunch.policy(mode: .plan, folderTrusted: true).collaboration.mode == "plan")
        #expect(CodexLaunch.policy(mode: .rules, folderTrusted: true).sandbox == .workspaceWrite(network: false))
        let table: [(PermissionMode, CodexApprovalPolicy, CodexSandboxPolicy, CodexSandboxMode, String)] = [
            (.rules, .onRequest, .workspaceWrite(network: false), .workspaceWrite, "default"),
            (.acceptEdits, .onRequest, .workspaceWrite(network: false), .workspaceWrite, "default"),
            (.plan, .onRequest, .readOnly(network: false), .readOnly, "plan"),
            (.bypass, .never, .workspaceWrite(network: false), .workspaceWrite, "default"),
        ]
        for (mode, approval, sandbox, threadSandbox, collaboration) in table {
            let p = CodexLaunch.policy(mode: mode, folderTrusted: true)
            #expect(p.approval == approval); #expect(p.sandbox == sandbox)
            #expect(p.threadSandbox == threadSandbox); #expect(p.collaboration.mode == collaboration)
        }
    }

    /// The shipped policy (spec §7.3): for an untrusted folder no encoder emits a writable sandbox.
    @Test func noEncoderWritesInAnUntrustedFolder() {
        for mode in PermissionMode.allCases {
            let p = CodexLaunch.policy(mode: mode, folderTrusted: false)
            let thread = CodexThreadParams(cwd: "/ws", sandbox: p.threadSandbox, approvalPolicy: p.approval, model: "m", effort: "e")
            let turn = CodexTurnParams(
                threadId: "t", input: [.text("x")], mode: p.collaboration, approvalPolicy: p.approval, sandbox: p.sandbox,
                model: "m", effort: "e", clientId: "c")
            let methods: [CodexMethod] = [.threadStart(thread), .threadResume(id: "t", thread), .turnStart(turn), .threadFork(id: "t", lastTurnId: nil)]
            for method in methods {
                let text = String(describing: method.params())
                #expect(!text.contains("workspace-write")); #expect(!text.contains("workspaceWrite")); #expect(!text.contains("danger"))
                #expect(!text.contains("\"never\""))
            }
        }
    }

    @Test func theConfigCarriesTheEffortAndTurnsHooksOffOnlyWhenAsked() {
        #expect(CodexLaunch.config(effort: "high") == ["model_reasoning_effort": "high"])
        #expect(CodexLaunch.config(effort: nil) == [:])
        #expect(CodexLaunch.config(effort: "high", hooksEnabled: false) == ["features.hooks": false, "model_reasoning_effort": "high"])
        #expect(CodexLaunch.config(effort: nil, hooksEnabled: false) == ["features.hooks": false])
    }

    @Test func theTerminalResumesTheThreadAndNeverReadsItAsAnOption() {
        #expect(CodexLaunch.terminalResume(executable: "/opt/homebrew/bin/codex", threadId: "thr-1")
            == ["/opt/homebrew/bin/codex", "resume", "--", "thr-1"])
        #expect(CodexLaunch.terminalResume(executable: "codex", threadId: "--yolo") == ["codex", "resume", "--", "--yolo"])
    }
}
