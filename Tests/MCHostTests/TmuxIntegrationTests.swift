import Foundation
import Testing
@testable import MCHost

let tmuxPath = "/opt/homebrew/bin/tmux"

/// Runs `body` against a private tmux server and always kills that server afterwards.
/// The server name is unique, so neither the default server nor `mission-control` is touched.
func withPrivateServer(_ body: (TmuxController, String) async throws -> Void) async throws {
    let server = "mc-test-\(UUID().uuidString.prefix(8).lowercased())"
    let runner = SystemProcessRunner()
    let tmux = URL(fileURLWithPath: tmuxPath)
    let controller = TmuxController(runner: runner, tmux: tmux, server: server)
    let socket = "/private/tmp/tmux-\(getuid())/\(server)"
    func cleanup() async {
        _ = try? await runner.run(tmux, ["-L", server, "kill-server"], stdin: nil)
        try? FileManager.default.removeItem(atPath: socket)
    }
    do {
        try await body(controller, server)
    } catch {
        await cleanup()
        throw error
    }
    await cleanup()
}

private func waitForCapture(_ controller: TmuxController, name: String, containing needle: String) async throws -> String {
    var text = ""
    for _ in 0..<50 {
        text = try await controller.capture(name: name, lines: 20)
        if text.contains(needle) { return text }
        try await Task.sleep(for: .milliseconds(100))
    }
    return text
}

@Test(.realProcesses, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
func tmuxLifecycle() async throws {
    try await withPrivateServer { controller, _ in
        #expect(try await controller.list().isEmpty)

        try await controller.start(
            name: "it-session", cwd: URL(fileURLWithPath: "/tmp"), env: ["MC_SESSION_ID": "abc"], command: ["cat"]
        )
        #expect(try await controller.list() == ["it-session"])

        try await controller.sendText(name: "it-session", text: "hello; $(echo nope) -l")
        let captured = try await waitForCapture(controller, name: "it-session", containing: "hello")
        #expect(captured.contains("hello; $(echo nope) -l"))

        try await controller.interrupt(name: "it-session")
        try await controller.kill(name: "it-session")
        #expect(try await controller.list().isEmpty)
    }
}

@Test(.realProcesses, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
func tmuxFailureSurfacesAsError() async throws {
    try await withPrivateServer { controller, _ in
        try await controller.start(name: "x", cwd: URL(fileURLWithPath: "/tmp"), env: [:], command: ["cat"])
        await #expect(throws: TmuxError.self) {
            try await controller.start(name: "x", cwd: URL(fileURLWithPath: "/tmp"), env: [:], command: ["cat"])
        }
        await #expect(throws: TmuxError.self) {
            try await controller.kill(name: "missing")
        }
    }
}

@Test(.realProcesses, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
func privateServerCleanupRunsOnFailure() async throws {
    struct Boom: Error {}
    let captured = Box()
    do {
        try await withPrivateServer { controller, server in
            captured.value = server
            try await controller.start(name: "y", cwd: URL(fileURLWithPath: "/tmp"), env: [:], command: ["cat"])
            throw Boom()
        }
    } catch is Boom {}
    let controller = TmuxController(
        runner: SystemProcessRunner(), tmux: URL(fileURLWithPath: tmuxPath), server: captured.value
    )
    #expect(try await controller.list().isEmpty)
}

private final class Box: @unchecked Sendable {
    var value = ""
}

/// Several lines reach the pane through `load-buffer` (stdin) and `paste-buffer`, and the
/// buffer is gone afterwards; the pane's screen reads back without history.
@Test(.realProcesses, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
func tmuxPastesSeveralLines() async throws {
    try await withPrivateServer { _, server in
        let runner = SystemProcessRunner()
        let tmux = URL(fileURLWithPath: tmuxPath)
        let controller = TmuxController(runner: runner, tmux: tmux, server: server, enterDelay: .milliseconds(50))
        try await controller.start(name: "paste", cwd: URL(fileURLWithPath: "/tmp"), env: [:], command: ["cat"])
        try await controller.sendText(name: "paste", text: "line one $(id)\nline two; -l")
        let captured = try await waitForCapture(controller, name: "paste", containing: "line two")
        #expect(captured.contains("line one $(id)"))
        #expect(captured.contains("line two; -l"))
        let buffers = try await runner.run(tmux, ["-L", server, "list-buffers"], stdin: nil)
        #expect(String(decoding: buffers.stdout, as: UTF8.self).isEmpty)
        let screen = try await controller.withKeyboard(name: "paste") { try await $0.screen() }
        #expect(screen.contains("line one $(id)"))
    }
}
