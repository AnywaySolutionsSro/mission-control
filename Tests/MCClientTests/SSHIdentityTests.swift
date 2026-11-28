import Foundation
import MCProtocol
import Testing
@testable import MCClient

struct SSHIdentityTests {
    static let key = "/Users/me/Library/Application Support/AI Mission Control/ssh/id_ed25519"
    static let knownHosts = "/Users/me/Library/Application Support/AI Mission Control/ssh/known_hosts"

    @Test func theOptionsOfferOnlyTheAppKeyAndTrustOnlyThePinnedHost() throws {
        let identity = try #require(SSHIdentity(keyPath: Self.key, knownHostsPath: Self.knownHosts))
        #expect(identity.options == [
            "-i", Self.key,
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "UserKnownHostsFile=\"\(Self.knownHosts)\"",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UpdateHostKeys=no",
            "-o", "PreferredAuthentications=publickey",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
        ])
    }

    @Test func pathsThatSSHWouldReadAsSyntaxAreRefused() {
        for bad in ["relative/key", "", "/tmp/a\"b", "/tmp/a\\b", "/tmp/a\nb", "/tmp/a\u{0}b"] {
            #expect(SSHIdentity(keyPath: bad, knownHostsPath: Self.knownHosts) == nil)
            #expect(SSHIdentity(keyPath: Self.key, knownHostsPath: bad) == nil)
        }
    }

    @Test func theIdentityGoesInFrontOfTheUsualArguments() throws {
        let host = try #require(HostAddress("me@studio"))
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let plain = try SSHCommand.arguments(host: host, socketPath: "/s/control.sock")
        #expect(try SSHCommand.arguments(host: host, socketPath: "/s/control.sock", identity: nil) == plain)
        let hardened = try SSHCommand.arguments(host: host, socketPath: "/s/control.sock", identity: identity)
        #expect(hardened == identity.options + plain)
        // Still: options, then `--`, the host, and the one remote command.
        #expect(Array(hardened.suffix(3)) == ["--", "me@studio", "nc -U '/s/control.sock'"])
        #expect(throws: SSHCommandError.unsafeSocketPath) {
            try SSHCommand.arguments(host: host, socketPath: "/s/$(id)", identity: identity)
        }
    }

    @Test func theChannelLaunchesSSHWithTheIdentity() async throws {
        let launcher = FakeLauncher()
        let host = try #require(HostAddress("studio"))
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let channel = try SSHChannel(host: host, socketPath: "/s/control.sock", launcher: launcher, identity: identity)
        #expect(launcher.launches.first?.arguments.prefix(4) == ["-i", "/k/id", "-o", "IdentitiesOnly=yes"])
        await channel.close()
    }
}
