import Foundation
import Testing
import MCProtocol
@testable import MCHost

private func decode(_ data: Data) throws -> [String: [[String: Any]]] {
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    return try #require(object?["hooks"] as? [String: [[String: Any]]])
}

@Test func goldenSettings() throws {
    let data = try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/opt/mc/mc-hook"))
    let command = { (kind: String, timeout: Int) in
        "{\"hooks\":[{\"command\":\"'/opt/mc/mc-hook' \(kind)\",\"timeout\":\(timeout),\"type\":\"command\"}],\"matcher\":\"\"}"
    }
    let expected = "{\"hooks\":{"
        + "\"Notification\":[\(command("notification", 86400))],"
        + "\"PermissionRequest\":[\(command("permissionRequest", 86400))],"
        + "\"PostCompact\":[\(command("postCompact", 10))],"
        + "\"PostToolUse\":[\(command("postToolUse", 10))],"
        + "\"PostToolUseFailure\":[\(command("postToolUseFailure", 10))],"
        + "\"PreCompact\":[\(command("preCompact", 10))],"
        + "\"PreToolUse\":[\(command("preToolUse", 10))],"
        + "\"SessionEnd\":[\(command("sessionEnd", 10))],"
        + "\"SessionStart\":[\(command("sessionStart", 10))],"
        + "\"Stop\":[\(command("stop", 86400))],"
        + "\"StopFailure\":[\(command("stopFailure", 86400))],"
        + "\"SubagentStart\":[\(command("subagentStart", 10))],"
        + "\"SubagentStop\":[\(command("subagentStop", 10))],"
        + "\"UserPromptSubmit\":[\(command("userPromptSubmit", 10))]},"
        + "\"statusLine\":{\"command\":\"'/opt/mc/mc-hook' statusline\",\"padding\":0,\"refreshInterval\":30,\"type\":\"command\"}}"
    #expect(String(decoding: data, as: UTF8.self) == expected)
}

/// Every hook kind except the status line has exactly one hook entry, and every kind
/// `mc-hook` understands is wired.
@Test func everyHookKindIsRegisteredOnce() throws {
    let hooks = try decode(try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/b/h")))
    let commands = hooks.values.compactMap { ($0[0]["hooks"] as? [[String: Any]])?[0]["command"] as? String }
    let kinds = Set(commands.map { String($0.split(separator: " ").last ?? "") })
    #expect(kinds == Set(HookKind.allCases.filter { $0 != .statusLine }.map(\.rawValue)))
    #expect(commands.count == HookKind.allCases.count - 1)
}

@Test func customTimeoutAppliesToTheWaitingHooksOnly() throws {
    let data = try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/b/h"), timeoutSeconds: 30)
    let hooks = try decode(data)
    let waiting: Set<String> = ["PermissionRequest", "Notification", "Stop", "StopFailure"]
    for (event, entry) in hooks {
        #expect(entry[0]["matcher"] as? String == "")
        let timeout = (entry[0]["hooks"] as? [[String: Any]])?[0]["timeout"] as? Int
        #expect(timeout == (waiting.contains(event) ? 30 : WorkerSettings.lifecycleTimeoutSeconds))
    }
}

@Test func statusLineRunsTheHookBinary() throws {
    let data = try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/Applications/it's/mc-hook"))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let statusLine = try #require(object["statusLine"] as? [String: Any])
    #expect(statusLine["type"] as? String == "command")
    #expect(statusLine["command"] as? String == "'/Applications/it'\\''s/mc-hook' statusline")
    #expect(statusLine["refreshInterval"] as? Int == WorkerSettings.statusLineRefreshSeconds)
    #expect(statusLine["padding"] as? Int == 0)
}

@Test func pathWithSpacesIsQuoted() throws {
    let hooks = try decode(try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/Applications/Mission Control/mc hook")))
    #expect(hooks["Stop"]?[0]["hooks"].flatMap { $0 as? [[String: Any]] }?[0]["command"] as? String == "'/Applications/Mission Control/mc hook' stop")
}

@Test func pathWithSingleQuoteIsEscaped() throws {
    let hooks = try decode(try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/tmp/it's/mc-hook")))
    #expect(
        hooks["PermissionRequest"]?[0]["hooks"].flatMap { $0 as? [[String: Any]] }?[0]["command"] as? String
            == "'/tmp/it'\\''s/mc-hook' permissionRequest"
    )
}

@Test func commandRunsHookBinaryThroughShellWithKindArgument() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mc it's \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = dir.appendingPathComponent("mc hook")
    try "#!/bin/sh\necho \"$1\"\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let hooks = try decode(try WorkerSettings.make(hookBinary: script))
    let command = try #require(hooks["Notification"]?[0]["hooks"].flatMap { $0 as? [[String: Any]] }?[0]["command"] as? String)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(String(decoding: output, as: UTF8.self) == "notification\n")
}

@Test func relativeBinaryRejected() {
    #expect(throws: WorkerSettingsError.hookBinaryNotAbsolute("mc-hook")) {
        try WorkerSettings.make(hookBinary: URL(string: "mc-hook")!)
    }
}

@Test(arguments: [0, -1])
func nonPositiveTimeoutRejected(timeout: Int) {
    #expect(throws: WorkerSettingsError.invalidTimeout(timeout)) {
        try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/b/h"), timeoutSeconds: timeout)
    }
}
