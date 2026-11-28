import Foundation
import Testing
@testable import MCHost

private func decode(_ data: Data) throws -> [String: [[String: Any]]] {
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    return try #require(object?["hooks"] as? [String: [[String: Any]]])
}

@Test func goldenSettings() throws {
    let data = try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/opt/mc/mc-hook"))
    let command = { (kind: String) in
        "{\"hooks\":[{\"command\":\"'/opt/mc/mc-hook' \(kind)\",\"timeout\":86400,\"type\":\"command\"}],\"matcher\":\"\"}"
    }
    let expected = "{\"hooks\":{"
        + "\"Notification\":[\(command("notification"))],"
        + "\"PermissionRequest\":[\(command("permissionRequest"))],"
        + "\"Stop\":[\(command("stop"))],"
        + "\"StopFailure\":[\(command("stopFailure"))]}}"
    #expect(String(decoding: data, as: UTF8.self) == expected)
}

@Test func customTimeout() throws {
    let data = try WorkerSettings.make(hookBinary: URL(fileURLWithPath: "/b/h"), timeoutSeconds: 30)
    let hooks = try decode(data)
    for entry in hooks.values {
        #expect(entry[0]["matcher"] as? String == "")
        #expect((entry[0]["hooks"] as? [[String: Any]])?[0]["timeout"] as? Int == 30)
    }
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
