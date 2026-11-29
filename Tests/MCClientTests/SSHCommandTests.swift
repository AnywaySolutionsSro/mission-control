import Foundation
import MCProtocol
import Testing
@testable import MCClient

@Suite struct SSHCommandTests {
    private let host = HostAddress("me@studio.local")!

    @Test func buildsExactArgumentsWithQuotedSocketPath() throws {
        let path = "/Users/me/Library/Application Support/MissionControl/control.sock"
        #expect(try SSHCommand.arguments(host: host, socketPath: path) == [
            "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=3",
            "-o", "ConnectTimeout=10", "-o", "Compression=yes", "--", "me@studio.local",
            "nc -U '/Users/me/Library/Application Support/MissionControl/control.sock'",
        ])
    }

    @Test(arguments: [
        "/Users/me/it's/control.sock", "relative/control.sock", "", "/tmp/$HOME.sock",
        "/tmp/`x`.sock", "/tmp/a\nb.sock", "~/control.sock",
    ])
    func refusesUnsafeSocketPaths(_ path: String) {
        #expect(throws: SSHCommandError.unsafeSocketPath) {
            try SSHCommand.arguments(host: host, socketPath: path)
        }
    }

    @Test func runsSystemSSH() {
        #expect(SSHCommand.executable.path == "/usr/bin/ssh")
    }
}
