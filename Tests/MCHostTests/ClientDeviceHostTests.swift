import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

private let fingerprint = "SHA256:" + String(repeating: "k", count: 43)

struct ClientStoreTests {
    @Test func recordsEachDeviceOnceAndCountsItsConnections() throws {
        let store = try Store(path: ":memory:")
        let first = Date(timeIntervalSince1970: 1_000)
        let later = Date(timeIntervalSince1970: 2_000)

        let new = try store.recordClient(address: "100.64.0.9", keyFingerprint: fingerprint, at: first)
        #expect(new.isNew)
        #expect(new.device == ClientDevice(address: "100.64.0.9", keyFingerprint: fingerprint, firstSeen: first, lastSeen: first, connections: 1))

        let again = try store.recordClient(address: "100.64.0.9", keyFingerprint: fingerprint, at: later)
        #expect(!again.isNew)
        #expect(again.device == ClientDevice(address: "100.64.0.9", keyFingerprint: fingerprint, firstSeen: first, lastSeen: later, connections: 2))
    }

    @Test func anotherAddressOrKeyIsAnotherDevice() throws {
        let store = try Store(path: ":memory:")
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(try store.recordClient(address: "100.64.0.9", keyFingerprint: fingerprint, at: now).isNew)
        #expect(try store.recordClient(address: "100.64.0.10", keyFingerprint: fingerprint, at: now.addingTimeInterval(1)).isNew)
        let anonymous = try store.recordClient(address: "100.64.0.9", keyFingerprint: nil, at: now.addingTimeInterval(2))
        #expect(anonymous.isNew)
        #expect(anonymous.device.keyFingerprint == nil)
        // The latest connection first.
        #expect(try store.clients().map(\.id) == ["100.64.0.9|", "100.64.0.10|" + fingerprint, "100.64.0.9|" + fingerprint])
    }
}

struct ClientEngineTests {
    @Test func aNewDeviceIsAnnouncedOnceToClientsAndThePhone() async throws {
        let logged = Mutex<[String]>([])
        let h = try EngineHarness(log: { line in logged.withLock { $0.append(line) } })
        defer { h.cleanup() }
        let recorder = StreamRecorder(await h.engine.subscribe(from: nil))

        await h.engine.noteClient(address: "100.64.0.9", keyFingerprint: fingerprint)
        #expect(await recorder.waitFor { $0.contains { if case .clientConnected = $0 { true } else { false } } })
        #expect(await eventually { h.poster.posted == ["A new device connected to AI Mission Control"] })

        h.clock.advance(by: 60)
        await h.engine.noteClient(address: "100.64.0.9", keyFingerprint: fingerprint)
        let devices = await h.engine.clients()
        #expect(devices.count == 1)
        #expect(devices.first?.connections == 2)
        #expect(devices.first?.firstSeen != devices.first?.lastSeen)
        let announced = recorder.events.filter { if case .clientConnected = $0 { true } else { false } }
        #expect(announced.count == 1)
        #expect(h.poster.posted.count == 1)
        #expect(logged.withLock { $0 } == [
            "host: client connected from 100.64.0.9 with key \(fingerprint) (new device)",
            "host: client connected from 100.64.0.9 with key \(fingerprint)",
        ])
        recorder.cancel()
    }

    @Test func whatTheRelaySendsIsReducedToAnAddressAndAFingerprint() async throws {
        let logged = Mutex<[String]>([])
        let h = try EngineHarness(ntfyEnabled: false, log: { line in logged.withLock { $0.append(line) } })
        defer { h.cleanup() }
        await h.engine.noteClient(address: "evil\u{1B}[2J <script>", keyFingerprint: "SHA256:not a fingerprint")
        let devices = await h.engine.clients()
        #expect(devices.map(\.address) == ["unknown"])
        #expect(devices.first?.keyFingerprint == nil)
        #expect(logged.withLock { $0 } == ["host: client connected from unknown with key unknown (new device)"])
    }

    @Test func aStoreFailureIsLoggedAndNothingIsAnnounced() async throws {
        let logged = Mutex<[String]>([])
        let h = try EngineHarness(log: { line in logged.withLock { $0.append(line) } })
        defer { h.cleanup() }
        try h.store.rawDatabase.execute("DROP TABLE clients")
        await h.engine.noteClient(address: "100.64.0.9", keyFingerprint: nil)
        #expect(await h.engine.clients().isEmpty)
        #expect(logged.withLock { $0.count } == 2)
        #expect(logged.withLock { $0.first?.hasPrefix("host: could not record the client from 100.64.0.9") } == true)
        #expect(logged.withLock { $0.last?.hasPrefix("host: could not list clients") } == true)
        #expect(h.poster.posted.isEmpty)
    }

    @Test func aRelayHelloIsNeverAnOrdinaryMessage() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let replies = await h.engine.handle(.relayHello(address: "100.64.0.9", keyFingerprint: nil))
        #expect(replies == [.error("unexpected relay hello")])
        #expect(await h.engine.clients().isEmpty)
    }
}

struct ClientControlServerTests {
    private func withControl(_ body: (EngineHarness) async throws -> Void) async throws {
        let harness = try EngineHarness()
        let control = try ControlServer(engine: harness.engine, path: harness.paths.controlSocket.path)
        try control.start()
        defer {
            control.stop()
            harness.cleanup()
        }
        try await body(harness)
    }

    @Test func theFirstLineMayNameTheDevice() async throws {
        try await withControl { h in
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.relayHello(address: "100.64.0.9", keyFingerprint: fingerprint), on: connection)
            try await send(ClientMessage.hello(cursor: nil), on: connection)
            let first = try await readMessage(ServerMessage.self, from: connection)
            #expect(first?.hostEvent?.isSnapshot == true)
            let devices = await h.engine.clients()
            #expect(devices.map(\.id) == ["100.64.0.9|" + fingerprint])
            // Announced by the relay: this subscriber is a laptop, for the phone's delay.
            #expect(await h.engine.remoteClientCount == 1)
            await connection.close()
            #expect(await eventually { await h.engine.remoteClientCount == 0 })
        }
    }

    /// The Studio's own window connects to the socket directly: it is no laptop.
    @Test func aDirectConnectionIsNotARemoteClient() async throws {
        try await withControl { h in
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.hello(cursor: nil), on: connection)
            let first = try await readMessage(ServerMessage.self, from: connection)
            #expect(first?.hostEvent?.isSnapshot == true)
            #expect(await h.engine.subscriberCount == 1)
            #expect(await h.engine.remoteClientCount == 0)
            await connection.close()
        }
    }

    @Test func aClientBehindTheRelayCannotRenameItself() async throws {
        try await withControl { h in
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            // The relay's line, then the client tries to claim another identity.
            try await send(ClientMessage.relayHello(address: "100.64.0.9", keyFingerprint: fingerprint), on: connection)
            try await send(ClientMessage.relayHello(address: "10.0.0.1", keyFingerprint: nil), on: connection)
            let reply = try await readMessage(ServerMessage.self, from: connection)
            #expect(reply == .error("unexpected relay hello"))
            // Nor after any other first message.
            let direct = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.listProjects, on: direct)
            _ = try await readMessage(ServerMessage.self, from: direct)
            try await send(ClientMessage.relayHello(address: "10.0.0.2", keyFingerprint: nil), on: direct)
            #expect(try await readMessage(ServerMessage.self, from: direct) == .error("unexpected relay hello"))
            #expect(await h.engine.clients().map(\.address) == ["100.64.0.9"])
            await connection.close()
            await direct.close()
        }
    }

    @Test func aNewDeviceEventPassesThroughDetailMappingUnchanged() {
        let date = Date(timeIntervalSince1970: 1)
        let device = ClientDevice(address: "100.64.0.9", keyFingerprint: nil, firstSeen: date, lastSeen: date, connections: 1)
        let message = ServerMessage.event(seq: 1, .clientConnected(device))
        #expect(message.mappingDetails { _ in "changed" } == message)
    }
}

struct RelayInstallTests {
    @Test func theRelayIsInstalledNextToTheHook() throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let bundled = h.base.appendingPathComponent("mc-relay-src")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bundled)
        #expect(try h.paths.installRelay(from: bundled))
        #expect(h.paths.installedRelay.path == h.paths.root.path + "/bin/mc-relay")
        #expect(try Data(contentsOf: h.paths.installedRelay) == Data(contentsOf: bundled))
        var info = stat()
        lstat(h.paths.installedRelay.path, &info)
        #expect(info.st_mode & 0o7777 == 0o755)
        #expect(try !h.paths.installRelay(from: bundled))
    }
}
