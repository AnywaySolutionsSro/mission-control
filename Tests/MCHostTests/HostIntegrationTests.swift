import Foundation
import MCCore
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// The real `mc-hook` from the build directory holding this test bundle (`swift build` builds it).
private func builtHookBinary() -> URL? {
    var info = Dl_info()
    guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
    var directory = URL(fileURLWithPath: String(cString: name)).deletingLastPathComponent()
    while directory.path != "/" {
        let candidate = directory.appendingPathComponent("mc-hook")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        directory = directory.deletingLastPathComponent()
    }
    return nil
}

private let allowJSON = #"{"hookSpecificOutput":{"decision":{"behavior":"allow"},"hookEventName":"PermissionRequest"}}"# + "\n"

/// A stand-in for `claude`: invoked as
/// `agent --settings <file> --permission-mode default --session-id <id> -- <prompt>`,
/// it records its arguments, then pipes one PermissionRequest payload through the real
/// `mc-hook` and saves what the hook printed. A prompt starting `read` asks for a Read, anything else
/// for `git push origin main`.
private func writeAgentScript(at url: URL, hook: URL, out: URL) throws {
    let script = """
        #!/bin/sh
        out=\(ShellQuote.quote(out.path))
        printf '%s\\n' "$@" > "$out/$MC_SESSION_ID.args"
        if [ "${8%% *}" = "read" ]; then
          payload='{"hook_event_name":"PermissionRequest","tool_name":"Read","tool_input":{"file_path":"/usr/include/stdio.h"}}'
        else
          payload='{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"git push origin main"}}'
        fi
        printf '%s' "$payload" | \(ShellQuote.quote(hook.path)) permissionRequest > "$out/$MC_SESSION_ID.tmp"
        mv "$out/$MC_SESSION_ID.tmp" "$out/$MC_SESSION_ID.json"
        """
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
}

private struct Rig {
    let paths: HostPaths
    let out: URL
    let projectPath: String
    let control: LineConnection
}

/// Real store file, real sockets, a private tmux server and the real `mc-hook`; everything
/// lives under a temporary root that is always removed, and the tmux server is always killed.
private func withRig(_ body: (Rig) async throws -> Void) async throws {
    let hook = try #require(builtHookBinary(), "run `swift build` first so mc-hook exists")
    let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-it-" + UUID().uuidString.prefix(8))
    defer { try? FileManager.default.removeItem(at: base) }
    let demo = base.appendingPathComponent("projects/demo")
    let out = base.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: demo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let agent = base.appendingPathComponent("agent.sh")
    try writeAgentScript(at: agent, hook: hook, out: out)

    let paths = HostPaths(root: base.appendingPathComponent("root"))
    try paths.prepare()
    let config = HostConfig(
        projectRoots: [base.appendingPathComponent("projects").path],
        ntfy: NtfyConfig(topic: "mc-unused", enabled: false),
        claudePath: agent.path, tmuxPath: tmuxPath
    ).addingProjects([demo.path])

    try await withPrivateServer { tmux, _ in
        let engine = HostEngine(
            store: try Store(path: paths.database.path), rules: RuleEngine(), tmux: tmux, notifier: nil,
            paths: paths, config: config, hookBinary: hook, clock: { Date() })
        try await engine.start()
        let hooks = try HookIntake(engine: engine, path: paths.hookSocket.path)
        let control = try ControlServer(engine: engine, path: paths.controlSocket.path)
        try hooks.start()
        try control.start()
        defer {
            hooks.stop()
            control.stop()
        }
        let client = try await UnixSocketClient.connect(path: paths.controlSocket.path)
        try await send(ClientMessage.hello(cursor: nil), on: client)
        #expect(try await readMessage(ServerMessage.self, from: client)?.hostEvent?.isSnapshot == true)
        try await body(Rig(paths: paths, out: out, projectPath: demo.path, control: client))
        await client.close()
    }
}

/// Starts a session through the control socket and returns its id.
private func startSession(_ rig: Rig, prompt: String) async throws -> String {
    try await send(ClientMessage.startSession(projectPath: rig.projectPath, prompt: prompt), on: rig.control)
    let started = try await readUntil(rig.control) { $0.hostEvent?.updatedSession?.task == prompt }
    return try #require(started.hostEvent?.updatedSession?.id)
}

/// Waits for the agent script to finish and returns what `mc-hook` printed.
private func hookOutput(_ rig: Rig, session: String) async throws -> String {
    let url = rig.out.appendingPathComponent(session + ".json")
    #expect(await eventually { FileManager.default.fileExists(atPath: url.path) })
    return try String(contentsOf: url, encoding: .utf8)
}

@Suite(.serialized, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
struct HostIntegrationTests {
    @Test func approvingFromTheControlSocketAllowsTheAgent() async throws {
        try await withRig { rig in
            let session = try await startSession(rig, prompt: "push it")
            let created = try await readUntil(rig.control) { $0.hostEvent?.createdDecision != nil }
            let record = try #require(created.hostEvent?.createdDecision)
            #expect(record.sessionId == session)
            #expect(record.headline == "demo · Bash: git push origin main")

            try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil), on: rig.control)
            #expect(try await hookOutput(rig, session: session) == allowJSON)
            let resolved = try await readUntil(rig.control) { $0.hostEvent?.resolvedDecision != nil }
            #expect(resolved.hostEvent?.resolvedDecision?.status == .allowed)

            let args = try String(contentsOf: rig.out.appendingPathComponent(session + ".args"), encoding: .utf8)
            let settings = rig.paths.settingsDir.appendingPathComponent(session + ".json").path
            #expect(args == "--settings\n\(settings)\n--permission-mode\ndefault\n--session-id\n\(session)\n--\npush it\n")
        }
    }

    @Test func denyingFromTheControlSocketDeniesWithTheMessage() async throws {
        try await withRig { rig in
            let session = try await startSession(rig, prompt: "push it")
            let created = try await readUntil(rig.control) { $0.hostEvent?.createdDecision != nil }
            let record = try #require(created.hostEvent?.createdDecision)
            try await send(ClientMessage.decide(id: record.id, verdict: .deny, message: "not on main"), on: rig.control)
            let output = try await hookOutput(rig, session: session)
            let decoded = try LineCodec.decode(JSONValue.self, from: Data(output.utf8))
            #expect(decoded == .object([
                "hookSpecificOutput": .object([
                    "hookEventName": .string("PermissionRequest"),
                    "decision": .object(["behavior": .string("deny"), "message": .string("not on main")]),
                ]),
            ]))
        }
    }

    @Test func ruleAllowedToolsNeverReachTheUser() async throws {
        try await withRig { rig in
            let session = try await startSession(rig, prompt: "read hosts")
            #expect(try await hookOutput(rig, session: session) == allowJSON)
            try await send(ClientMessage.listProjects, on: rig.control)
            // The next message after the session events is the projects reply: no decision card.
            let next = try await readUntil(rig.control) { message in
                if case .projects = message { return true }
                return message.hostEvent?.createdDecision != nil
            }
            guard case .projects = next else {
                Issue.record("a rule-allowed tool must not create a pending decision")
                return
            }
        }
    }
}
