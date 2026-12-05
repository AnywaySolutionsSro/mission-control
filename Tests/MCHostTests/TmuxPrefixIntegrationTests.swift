import Foundation
import Testing
@testable import MCHost

@Test(.realProcesses, .enabled(if: FileManager.default.isExecutableFile(atPath: tmuxPath)))
func prefixOfLiveSessionNameIsNotMatched() async throws {
    try await withPrivateServer { controller, _ in
        try await controller.start(name: "proj-abc123", cwd: URL(fileURLWithPath: "/tmp"), env: [:], command: ["cat"])
        await #expect(throws: TmuxError.self) { try await controller.kill(name: "proj-abc") }
        #expect(try await controller.list() == ["proj-abc123"])
        try await controller.kill(name: "proj-abc123")
    }
}
