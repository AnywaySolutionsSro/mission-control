import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Forwards a crashed app left behind are found by their exact command line and by having
/// launchd as their parent; nothing else is ever asked to exit.
struct OrphanedForwardsTests {
    static let host = HostAddress("studio.local")!

    /// A forward's command line as `ps` prints it.
    static func command(local: Int = 5173, remote: Int = 5173, address: ListenAddress = .loopbackV4) throws -> String {
        let arguments = try PortForwardCommand.arguments(
            host: host, localPort: local, remotePort: remote, remoteAddress: address)
        return ([PortForwardCommand.executable.path] + arguments).joined(separator: " ")
    }

    @Test func aForwardWhoseAppIsGoneIsFound() throws {
        let listing = """
              412     1 \(try Self.command())
              413   900 \(try Self.command(local: 5174))
              414     1 \(try Self.command(local: 8081, remote: 8080, address: .loopbackV6))
              415     1 /usr/bin/ssh -N -L 127.0.0.1:5173:127.0.0.1:5173 -- studio.local
              416     1 /usr/sbin/sshd -D
            x 417     1 \(try Self.command())
              418     y \(try Self.command())
                1     1 \(try Self.command())
              419
            """
        // 413 still has its app; 415 is someone's own ssh; 1 is launchd itself.
        #expect(OrphanedForwards.orphans(in: listing) == [412, 414])
        #expect(OrphanedForwards.orphans(in: "").isEmpty)
    }

    @Test func onlyTheExactCommandLineCounts() throws {
        let ours = try Self.command()
        #expect(OrphanedForwards.isForward(ours))
        #expect(OrphanedForwards.isForward(try Self.command(address: .loopbackV6)))
        // The shape `PortForwardCommand` writes, token for token.
        #expect(ours.hasPrefix("/usr/bin/ssh -N -o ControlMaster=no -o ControlPath=none "))
        #expect(ours.hasSuffix(
            " -o ExitOnForwardFailure=yes -o GatewayPorts=no -o ForwardAgent=no -o ForwardX11=no"
                + " -L 127.0.0.1:5173:127.0.0.1:5173 -- studio.local"))

        let head = String(ours[..<ours.range(of: "-L 127.0.0.1:")!.upperBound])
        // Another executable, a missing option, a remote command, or a target off the loopback.
        #expect(!OrphanedForwards.isForward(ours.replacingOccurrences(of: "/usr/bin/ssh", with: "/tmp/ssh")))
        #expect(!OrphanedForwards.isForward(ours.replacingOccurrences(of: " -o GatewayPorts=no", with: "")))
        #expect(!OrphanedForwards.isForward(ours + " rm -rf /"))
        #expect(!OrphanedForwards.isForward(head + "5173:10.0.0.7:22 -- studio.local"))
        #expect(!OrphanedForwards.isForward(head + "x:127.0.0.1:5173 -- studio.local"))
        #expect(!OrphanedForwards.isForward(head + "5173:127.0.0.1:y -- studio.local"))
        #expect(!OrphanedForwards.isForward(head + "5173:5173 -- studio.local"))
        #expect(!OrphanedForwards.isForward(head + "5173 -- studio.local"))
        #expect(!OrphanedForwards.isForward(head + "5173:127.0.0.1:5173 studio.local extra"))
    }

    @Test func theSweepAsksEachOrphanToExit() throws {
        // A process of this test stands in for the orphan: the listing says it is one.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        let listing = "  \(sleeper.processIdentifier) 1 \(try Self.command())\n  999999999 77 \(try Self.command())\n"
        #expect(OrphanedForwards.sweep(listing: listing) == 1)
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal && sleeper.terminationStatus == SIGTERM)
        // No listing, or no orphan in it: nothing is touched.
        #expect(OrphanedForwards.sweep(listing: nil) == 0)
        #expect(OrphanedForwards.sweep(listing: "  70 900 /bin/zsh\n") == 0)
    }

    @Test func theRealListingNamesThisProcess() throws {
        let listing = try #require(OrphanedForwards.listing())
        let own = "\(ProcessInfo.processInfo.processIdentifier)"
        #expect(listing.split(separator: "\n").contains { $0.split(separator: " ").first.map(String.init) == own })
        #expect(OrphanedForwards.listing(ps: URL(fileURLWithPath: "/nonexistent/ps")) == nil)
        // The test runner's own children are never orphans, so the real sweep ends none of them.
        #expect(OrphanedForwards.sweep() >= 0)
    }

    @Test func terminateAsksAProcessToExit() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        OrphanedForwards.terminate(sleeper.processIdentifier)
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal)
        #expect(sleeper.terminationStatus == SIGTERM)
    }
}
