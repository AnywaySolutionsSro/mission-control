import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The exact `-c` overrides every Codex session passes for `/opt/mc/bin/mc-hook`.
private let goldenHooks = [
    "-c", #"hooks.PermissionRequest=[{matcher="",hooks=[{type="command",command="'/opt/mc/bin/mc-hook' codex PermissionRequest",timeout=86400}]}]"#,
    "-c", #"hooks.PreToolUse=[{matcher="",hooks=[{type="command",command="'/opt/mc/bin/mc-hook' codex PreToolUse",timeout=30}]}]"#,
    "-c", #"hooks.Stop=[{matcher="",hooks=[{type="command",command="'/opt/mc/bin/mc-hook' codex Stop",timeout=30}]}]"#,
    "-c", #"hooks.SessionStart=[{matcher="",hooks=[{type="command",command="'/opt/mc/bin/mc-hook' codex SessionStart",timeout=30}]}]"#,
]

private let hook = URL(fileURLWithPath: "/opt/mc/bin/mc-hook")

@Suite struct CodexCommandTests {
    @Test(arguments: [
        (PermissionMode.rules, "on-request"),
        (.acceptEdits, "on-request"),
        (.bypass, "never"),
    ])
    func eachModeHasItsExactArguments(_ mode: PermissionMode, _ policy: String) throws {
        let head = ["/c/codex", "--cd", "/p/demo", "--sandbox", "workspace-write", "--ask-for-approval", policy, "--no-alt-screen"]
        #expect(CodexCommand.approvalPolicy(for: mode) == policy)
        #expect(try CodexCommand.arguments(
            codexPath: "/c/codex", hookBinary: hook, projectPath: "/p/demo", mode: mode, prompt: "-rf now"
        ) == head + goldenHooks + ["--", "-rf now"])
        #expect(try CodexCommand.arguments(
            codexPath: "/c/codex", hookBinary: hook, projectPath: "/p/demo", mode: mode, prompt: nil
        ) == head + goldenHooks)
    }

    @Test func noModeLeavesTheSandboxOrBypassesApprovals() throws {
        for mode in PermissionMode.allCases {
            let args = try CodexCommand.arguments(
                codexPath: "/c", hookBinary: hook, projectPath: "/p", mode: mode, prompt: "do it now")
            #expect(!args.contains("danger-full-access"))
            #expect(!args.contains { $0.hasPrefix("--dangerously") || $0 == "--full-auto" || $0 == "--approve-for-me" })
        }
    }

    /// Codex trusts a hook by a hash of its definition: it must not vary between sessions.
    @Test func theHookDefinitionsAreTheSameForEverySession() throws {
        let first = try CodexCommand.arguments(
            codexPath: "/c", hookBinary: hook, projectPath: "/p/one", mode: .rules, prompt: "fix the bug")
        let second = try CodexCommand.arguments(
            codexPath: "/c", hookBinary: hook, projectPath: "/p/two", mode: .bypass, prompt: nil)
        let overrides = { (args: [String]) in args.enumerated().filter { $0.offset > 0 && args[$0.offset - 1] == "-c" }.map(\.element) }
        #expect(overrides(first) == overrides(second))
        #expect(overrides(first).count == 4)
        #expect(try CodexCommand.hookOverrides(hookBinary: hook) == goldenHooks)
    }

    @Test func awkwardHookPathsAreQuotedForTheShellAndTOML() throws {
        let overrides = try CodexCommand.hookOverrides(hookBinary: URL(fileURLWithPath: #"/Apps/It's "MC"\x/mc hook"#))
        #expect(overrides[1] == #"hooks.PermissionRequest=[{matcher="",hooks=[{type="command",command="'/Apps/It'\\''s \"MC\"\\x/mc hook' codex PermissionRequest",timeout=86400}]}]"#)
    }

    @Test func badHookPathsAreRefused() {
        #expect(throws: CodexCommandError.hookBinaryNotAbsolute("bin/mc-hook")) {
            try CodexCommand.hookOverrides(hookBinary: URL(string: "bin/mc-hook")!)
        }
        #expect(throws: CodexCommandError.invalidHookBinary("/a\nb/mc-hook")) {
            try CodexCommand.hookOverrides(hookBinary: URL(fileURLWithPath: "/a\nb/mc-hook"))
        }
    }

    @Test func dialogsAreDetectedButNeverAnswered() {
        #expect(CodexDialog.detect(in: "  Trust this folder?\n  1. Trust and continue") == .folderTrust)
        #expect(CodexDialog.detect(in: "Hooks need review — 2 hooks are new or changed") == .hookReview)
        #expect(CodexDialog.detect(in: "› Ask Codex to do anything") == nil)
        #expect(CodexDialog.allCases.map(\.rawValue) == ["folderTrust", "hookReview"])
    }
}

@Suite struct CodexConfigTests {
    private let home = "/Users/tester"

    @Test func defaultsFindCodexWhenPresent() throws {
        let all = try HostConfig.makeDefault(home: home) { _ in true }
        #expect(all.codexPath == "/Users/tester/.local/bin/codex")
        let brew = try HostConfig.makeDefault(home: home) { !$0.hasPrefix("/Users") }
        #expect(brew.codexPath == "/opt/homebrew/bin/codex")
        let none = try HostConfig.makeDefault(home: home) { !$0.hasSuffix("codex") }
        #expect(none.codexPath == nil)
    }

    @Test func aConfigFromBeforeCodexDecodesAndGetsItOnLoad() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-cdx-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        let old = HostConfig(projectRoots: ["~/code"], ntfy: NtfyConfig(topic: "t"), claudePath: "/c", tmuxPath: "/t")
        try old.save(to: url)
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("codexPath"))
        #expect(try HostConfig.load(from: url).codexPath == nil)

        // Still no codex: nothing changes.
        #expect(try HostConfig.loadOrCreate(at: url, home: home) { _ in false } == old)
        let filled = try HostConfig.loadOrCreate(at: url, home: home) { $0 == "/usr/local/bin/codex" }
        #expect(filled.codexPath == "/usr/local/bin/codex")
        #expect(try HostConfig.load(from: url).codexPath == "/usr/local/bin/codex")
        // A known path is kept even when another candidate exists.
        #expect(try HostConfig.loadOrCreate(at: url, home: home) { _ in true }.codexPath == "/usr/local/bin/codex")
    }

    @Test func aRelativeCodexPathIsRefused() {
        let config = HostConfig(
            projectRoots: ["~/code"], ntfy: NtfyConfig(topic: "t"), claudePath: "/c", tmuxPath: "/t", codexPath: "codex")
        #expect(throws: HostConfigError.notAbsolute("codex")) { try config.validate() }
    }
}
