import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCClient

@Suite(.timeLimit(.minutes(1))) struct LocalSocketChannelTests {
    @Test func exchangesLinesWithTheServer() async throws {
        let server = try TestSocketServer()
        let channel = try LocalSocketChannel(path: server.path)
        let peer = try server.accept()
        defer { close(peer) }

        try await channel.write(Data("hello\n".utf8))
        #expect(RawIO.readLine(peer) == "hello")

        let lines = channel.lines()
        #expect(channel.bytesReceived == 0)
        RawIO.send(peer, "a\nb\npartial")
        shutdown(peer, SHUT_WR)
        #expect(try await lines.strings() == ["a", "b"])
        // The unfinished line's bytes were counted too.
        #expect(channel.bytesReceived == 11)
        await channel.close()
    }

    @Test func closeEndsLinesAndRefusesWrites() async throws {
        let server = try TestSocketServer()
        let channel = try LocalSocketChannel(path: server.path)
        let peer = try server.accept()
        defer { close(peer) }

        let lines = channel.lines()
        await channel.close()
        #expect(try await lines.strings() == [])
        await #expect(throws: ChannelError.closed) { try await channel.write(Data("x\n".utf8)) }
    }

    @Test func linesCanBeReadOnlyOnce() async throws {
        let server = try TestSocketServer()
        let channel = try LocalSocketChannel(path: server.path)
        let peer = try server.accept()
        defer { close(peer) }

        _ = channel.lines()
        await #expect(throws: ChannelError.alreadyReading) { try await channel.lines().strings() }
        await channel.close()
    }

    @Test func oversizedLineEndsTheStream() async throws {
        let server = try TestSocketServer()
        let channel = try LocalSocketChannel(path: server.path)
        let peer = try server.accept()
        defer { close(peer) }

        let lines = channel.lines()
        let sender = Task.detached {
            RawIO.send(peer, Data(repeating: UInt8(ascii: "a"), count: LineCodec.maxLineBytes + 1))
        }
        await #expect(throws: LineCodecError.tooLarge) { try await lines.strings() }
        await channel.close()
        await sender.value
    }

    @Test func writeAfterThePeerLeavesThrows() async throws {
        let server = try TestSocketServer()
        let channel = try LocalSocketChannel(path: server.path)
        let peer = try server.accept()
        close(peer)

        await #expect(throws: ChannelError.self) {
            for _ in 0..<64 { try await channel.write(Data("x\n".utf8)) }
        }
        await channel.close()
    }

    @Test func refusesAServerOwnedByAnotherUser() throws {
        let server = try TestSocketServer()
        #expect(throws: ChannelError.peerRejected) {
            try LocalSocketChannel(path: server.path, expectedPeerUID: getuid() + 1)
        }
        let peer = try server.accept()
        defer { close(peer) }
        // The rejected connection was closed straight away.
        #expect(RawIO.readLine(peer) == nil)
    }

    @Test func hasNoDiagnostics() async throws {
        let server = try TestSocketServer()
        let channel = try LocalSocketChannel(path: server.path, expectedPeerUID: getuid())
        #expect(await channel.diagnostics() == nil)
        await channel.close()
    }

    @Test func connectingToAMissingSocketFails() throws {
        let server = try TestSocketServer()
        #expect(throws: ChannelError.system(ENOENT)) {
            try LocalSocketChannel(path: server.path + ".missing")
        }
    }

    @Test(arguments: ["", String(repeating: "a", count: 104), "/tmp/a\u{0}b"])
    func refusesInvalidPaths(_ path: String) {
        #expect(throws: ChannelError.invalidSocketPath) { try LocalSocketChannel(path: path) }
    }

    @Test func droppingAnUnreadChannelReleasesIt() async throws {
        let server = try TestSocketServer()
        let peer = try server.accept(afterConnecting: { _ = try LocalSocketChannel(path: server.path) })
        defer { close(peer) }
        #expect(RawIO.readLine(peer) == nil)
    }
}

extension TestSocketServer {
    /// Runs `connect`, then accepts the connection it made.
    func accept(afterConnecting connect: () throws -> Void) throws -> Int32 {
        try connect()
        return try accept()
    }
}
