import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCRelayKit

struct RelayForwardRequestTests {
    @Test func aPlainUnprivilegedPortIsAForward() {
        #expect(RelayRequest.classify(originalCommand: "forward 5173") == .forward(port: 5173))
        #expect(RelayRequest.classify(originalCommand: "forward 1024") == .forward(port: 1024))
        #expect(RelayRequest.classify(originalCommand: "forward 65535") == .forward(port: 65535))
    }

    @Test(arguments: [
        "forward", "forward ", "forward  5173", "forward 5173 ", "forward 5173 6000", "forward 5173; id",
        "forward 5173\nid", "forward $(id)", "forward 0", "forward 05173", "forward 80", "forward 22", "forward 1023",
        "forward 65536", "forward 99999", "forward 123456", "forward -1", "forward +5173", "forward 0x1435",
        "forward 5_173", "forward ５１７３", "forward 5173\u{0}", "FORWARD 5173", "forwardx 5173", " forward 5173",
        "forward\t5173", "forward 51.73", "forward 1e4",
    ])
    func anythingElseIsRefused(command: String) {
        #expect(RelayRequest.classify(originalCommand: command) == .refused)
    }
}

/// The relay's surroundings for forward mode, with short timeouts.
private struct ForwardRig {
    let input = TestPipe()
    let output = TestPipe()
    let errors = TestPipe()
    var limits = RelayForward.Limits(idleTimeoutMs: 5_000, authorizationTimeoutMs: 2_000)

    func send(_ text: String, thenClose: Bool) {
        _ = text.withCString { write(input.write, $0, strlen($0)) }
        if thenClose { input.close(input.write) }
    }

    func run(socket: String, command: String) -> Int32 {
        let system = Relay.System(
            input: input.read, output: output.write, errorOutput: errors.write,
            isExecutable: { _ in false }, exec: { _, _ in }, forwardLimits: limits)
        return Relay.run(
            arguments: ["--socket", socket, "--key", fingerprint],
            environment: ["SSH_ORIGINAL_COMMAND": command, "SSH_CONNECTION": "100.64.0.9 50000 100.64.0.1 22"],
            system: system)
    }

    func cleanup() {
        input.closeAll()
        output.closeAll()
        errors.closeAll()
    }
}

struct RelayForwardModeTests {
    @Test func anAllowedPortCarriesBytesBothWaysAndHalfCloses() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        let host = try ForwardHost.allowing(server.port, at: .loopbackV4)
        defer { host.stop() }
        let rig = ForwardRig()
        defer { rig.cleanup() }
        rig.send("GET / HTTP/1.0\r\n\r\n", thenClose: true)

        #expect(rig.run(socket: host.path, command: "forward \(server.port)") == 0)

        // The server's answer came back after the laptop stopped sending.
        #expect(rig.output.drain() == "GET / HTTP/1.0\r\n\r\n")
        #expect(host.lines.count == 2)
        let hello = try LineCodec.decode(ClientMessage.self, from: Data((host.lines[0] + "\n").utf8))
        #expect(hello == .relayHello(address: "100.64.0.9", keyFingerprint: fingerprint))
        #expect(host.lines[1] == #"{"authorizeForward":{"port":\#(server.port)}}"#)
    }

    @Test func anIPv6OnlyListenerIsReachedOnItsLoopback() throws {
        let server = try LoopbackServer(ipv6: true, behaviour: .greetAndClose("hello over ::1\n"))
        defer { server.stop() }
        let host = try ForwardHost.allowing(server.port, at: .loopbackV6)
        defer { host.stop() }
        let rig = ForwardRig()
        defer { rig.cleanup() }
        #expect(rig.run(socket: host.path, command: "forward \(server.port)") == 0)
        #expect(rig.output.drain() == "hello over ::1\n")
    }

    @Test func aRefusedPortIsNeverConnected() throws {
        let server = try LoopbackServer(behaviour: .greetAndClose("secret\n"))
        defer { server.stop() }
        let host = try ForwardHost.allowing(server.port, at: nil)
        defer { host.stop() }
        let rig = ForwardRig()
        defer { rig.cleanup() }
        #expect(rig.run(socket: host.path, command: "forward \(server.port)") == Relay.refusedStatus)
        #expect(rig.output.drain().isEmpty)
        #expect(rig.errors.drain() == "mc-relay: port \(server.port) is not a dev server of a live session\n")
    }

    @Test(arguments: [
        #"{"forwardAuthorized":{"port":1,"address":"127.0.0.1"}}"# + "\n",
        #"{"error":"ports not available"}"# + "\n",
        "not json\n",
        String(repeating: "x", count: RelayForward.maxReplyBytes + 10) + "\n",
    ])
    func anythingButAMatchingAllowIsARefusal(reply: String) throws {
        let host = try ForwardHost(reply: reply)
        defer { host.stop() }
        let rig = ForwardRig()
        defer { rig.cleanup() }
        #expect(rig.run(socket: host.path, command: "forward 4321") == Relay.refusedStatus)
    }

    @Test func aHostThatDoesNotAnswerOrHangsUpRefuses() throws {
        let silent = try ForwardHost(reply: nil)
        defer { silent.stop() }
        var rig = ForwardRig()
        rig.limits.authorizationTimeoutMs = 100
        defer { rig.cleanup() }
        #expect(rig.run(socket: silent.path, command: "forward 4321") == Relay.refusedStatus)
        let partial = try ForwardHost(reply: #"{"forwardAuthorized""#)
        defer { partial.stop() }
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.2)
            partial.hangUp()
        }
        #expect(rig.run(socket: partial.path, command: "forward 4321") == Relay.refusedStatus)
    }

    @Test func noHostOrNothingListeningFails() throws {
        let rig = ForwardRig()
        defer { rig.cleanup() }
        #expect(rig.run(socket: "/nonexistent/control.sock", command: "forward 4321") == Relay.failedStatus)
        // Allowed, but the dev server is gone by the time the relay connects.
        let closed = try LoopbackServer()
        let port = closed.port
        closed.stop()
        let host = try ForwardHost.allowing(port, at: .any)
        defer { host.stop() }
        #expect(rig.run(socket: host.path, command: "forward \(port)") == Relay.failedStatus)
        #expect(rig.errors.drain().hasSuffix("mc-relay: nothing accepts connections on port \(port)\n"))
    }

    @Test func aHostThatStopsEndsTheForward() throws {
        let server = try LoopbackServer(behaviour: .silent)
        defer { server.stop() }
        let host = try ForwardHost.allowing(server.port, at: .loopbackV4)
        defer { host.stop() }
        let rig = ForwardRig()
        defer { rig.cleanup() }
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.3)
            host.hangUp()
        }
        #expect(rig.run(socket: host.path, command: "forward \(server.port)") == Relay.failedStatus)
        #expect(rig.errors.drain() == "mc-relay: AI Mission Control stopped\n")
    }

    @Test func anIdleForwardEnds() throws {
        let server = try LoopbackServer(behaviour: .silent)
        defer { server.stop() }
        let host = try ForwardHost.allowing(server.port, at: .loopbackV4)
        defer { host.stop() }
        var rig = ForwardRig()
        rig.limits.idleTimeoutMs = 150
        defer { rig.cleanup() }
        #expect(rig.run(socket: host.path, command: "forward \(server.port)") == 0)
    }

    @Test func aBrokenLaptopSideFails() throws {
        let server = try LoopbackServer(behaviour: .greetAndClose("lost\n"))
        defer { server.stop() }
        let host = try ForwardHost.allowing(server.port, at: .loopbackV4)
        defer { host.stop() }
        let rig = ForwardRig()
        defer { rig.cleanup() }
        // Nobody reads the laptop's side any more: writing the answer fails.
        rig.output.close(rig.output.read)
        #expect(rig.run(socket: host.path, command: "forward \(server.port)") == Relay.failedStatus)
    }

    @Test func theDefaultLimits() {
        let limits = RelayForward.Limits()
        #expect(limits.idleTimeoutMs == 15 * 60 * 1000)
        #expect(limits.authorizationTimeoutMs == 10_000)
        #expect(Relay.System(input: 0, output: 1, errorOutput: 2, isExecutable: { _ in false }, exec: { _, _ in }).forwardLimits == limits)
    }
}

struct RelayForwardPumpTests {
    @Test func aFailedWaitFails() {
        let pipe = TestPipe()
        defer { pipe.closeAll() }
        let ending = RelayForward.pump(
            input: pipe.read, output: pipe.write, socket: pipe.read, control: pipe.read, idleTimeoutMs: 10,
            wait: { _, _, _ in -1 })
        #expect(ending == .failed)
    }

    @Test func readErrorsFail() throws {
        // A directory polls readable and fails every read.
        let directory = open(NSTemporaryDirectory(), O_RDONLY)
        defer { close(directory) }
        let quiet = TestPipe()
        defer { quiet.closeAll() }
        #expect(RelayForward.pump(input: directory, output: quiet.write, socket: quiet.read, control: quiet.read, idleTimeoutMs: 1000) == .failed)
        #expect(RelayForward.pump(input: quiet.read, output: quiet.write, socket: directory, control: quiet.read, idleTimeoutMs: 1000) == .failed)
    }

    @Test func aRefusedWriteToThePortFails() {
        let input = TestPipe()
        let quiet = TestPipe()
        defer {
            input.closeAll()
            quiet.closeAll()
        }
        _ = write(input.write, "x", 1)
        // A read-only descriptor stands in for a port that refuses writes.
        #expect(RelayForward.pump(input: input.read, output: quiet.write, socket: quiet.read, control: quiet.read, idleTimeoutMs: 1000) == .failed)
    }
}
