import Foundation
import Testing
@testable import MCHost

@Test(.realProcesses, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
func prefixOfLiveSessionNameIsNotMatched() async throws {
    try await withPrivateServer { controller, _ in
        try await controller.start(name: "proj-abc123", cwd: URL(fileURLWithPath: "/tmp"), env: [:], command: ["cat"])
        await #expect(throws: TmuxError.self) { try await controller.sendText(name: "proj-abc", text: "intruder") }
        await #expect(throws: TmuxError.self) { try await controller.interrupt(name: "proj-abc") }
        await #expect(throws: TmuxError.self) { _ = try await controller.capture(name: "proj-abc", lines: 5) }
        await #expect(throws: TmuxError.self) { try await controller.kill(name: "proj-abc") }

        #expect(try await controller.list() == ["proj-abc123"])
        let screen = try await controller.capture(name: "proj-abc123", lines: 20)
        #expect(!screen.contains("intruder"))
        try await controller.kill(name: "proj-abc123")
    }
}
