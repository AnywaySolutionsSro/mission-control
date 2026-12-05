import Foundation
import Testing
@testable import MCProtocol

struct ClientDeviceTests {
    static let fingerprint = "SHA256:" + String(repeating: "aB3+/", count: 8) + "abc"

    @Test func onlyAnIPLiteralIsAnAddress() {
        #expect(ClientDevice.address(from: "100.101.102.103") == "100.101.102.103")
        #expect(ClientDevice.address(from: "fd7a:115c:a1e0::AB12") == "fd7a:115c:a1e0::AB12")
        for hostile in ["", "studio.local", "1.2.3.4 extra", "1.2.3.4\n", "<b>", "1.2.3.4\u{1B}[0m", String(repeating: "1", count: 65)] {
            #expect(ClientDevice.address(from: hostile) == "unknown")
        }
        #expect(ClientDevice.address(from: nil) == ClientDevice.unknownAddress)
    }

    @Test func theAddressIsTheFirstFieldOfSSHConnection() {
        #expect(ClientDevice.address(fromConnection: "100.64.0.9 51234 100.64.0.1 22") == "100.64.0.9")
        #expect(ClientDevice.address(fromConnection: "") == "unknown")
        #expect(ClientDevice.address(fromConnection: nil) == "unknown")
        #expect(ClientDevice.address(fromConnection: "evil;id 1 2 3") == "unknown")
    }

    @Test func onlyASHA256FingerprintIsAFingerprint() {
        #expect(ClientDevice.fingerprint(from: Self.fingerprint) == Self.fingerprint)
        #expect(ClientDevice.fingerprint(from: nil) == nil)
        #expect(ClientDevice.fingerprint(from: "MD5:" + String(repeating: "a", count: 43)) == nil)
        #expect(ClientDevice.fingerprint(from: "SHA256:short") == nil)
        #expect(ClientDevice.fingerprint(from: "SHA256:" + String(repeating: "=", count: 43)) == nil)
        #expect(ClientDevice.fingerprint(from: Self.fingerprint + "a") == nil)
    }

    @Test func aDeviceIsOneAddressAndKey() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let device = ClientDevice(address: "100.64.0.9", keyFingerprint: Self.fingerprint, firstSeen: date, lastSeen: date, connections: 1)
        let anonymous = ClientDevice(address: "100.64.0.9", keyFingerprint: nil, firstSeen: date, lastSeen: date, connections: 1)
        #expect(device.id == "100.64.0.9|" + Self.fingerprint)
        #expect(anonymous.id == "100.64.0.9|")
    }

    @Test func aNewDeviceEventRoundTripsAndOlderClientsSkipIt() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let device = ClientDevice(address: "100.64.0.9", keyFingerprint: Self.fingerprint, firstSeen: date, lastSeen: date, connections: 1)
        let line = try LineCodec.encode(ServerMessage.event(seq: 4, .clientConnected(device)))
        #expect(try LineCodec.decode(ServerMessage.self, from: line) == .event(seq: 4, .clientConnected(device)))
        // What a client that predates the event sees: an unknown key, read as `.unknown`.
        let renamed = String(decoding: line, as: UTF8.self).replacingOccurrences(of: "clientConnected", with: "somethingNewer")
        #expect(try LineCodec.decode(ServerMessage.self, from: Data(renamed.utf8)) == .event(seq: 4, .unknown))
    }

    @Test func theRelaysHelloRoundTrips() throws {
        let hello = ClientMessage.relayHello(address: "100.64.0.9", keyFingerprint: nil)
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(hello)) == hello)
    }
}
