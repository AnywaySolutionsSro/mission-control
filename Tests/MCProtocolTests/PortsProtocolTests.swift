import Foundation
import Testing
@testable import MCProtocol

struct PortsProtocolTests {
    let port = SessionPort(sessionId: "s-1", port: 4321, processName: "node", address: .loopbackV6)

    @Test func messagesRoundTrip() throws {
        for message in [ClientMessage.watchPorts(sessionId: "s-1"), .unwatchPorts(sessionId: "s-1")] {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
        let reply = ServerMessage.ports(sessionId: "s-1", ports: [port])
        #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(reply)) == reply)
    }

    @Test func forwardAuthorizationRoundTripsWithAStableShape() throws {
        let ask = ClientMessage.authorizeForward(port: 5173)
        #expect(String(decoding: try LineCodec.encode(ask), as: UTF8.self) == #"{"authorizeForward":{"port":5173}}"# + "\n")
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(ask)) == ask)
        for reply in [ServerMessage.forwardAuthorized(port: 5173, address: .loopbackV6), .forwardAuthorized(port: 22, address: nil)] {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(reply)) == reply)
        }
        let allowed = #"{"forwardAuthorized":{"port":5173,"address":"*"}}"#
        #expect(try LineCodec.decode(ServerMessage.self, from: Data(allowed.utf8)) == .forwardAuthorized(port: 5173, address: .any))
        let refused = #"{"forwardAuthorized":{"port":5173}}"#
        #expect(try LineCodec.decode(ServerMessage.self, from: Data(refused.utf8)) == .forwardAuthorized(port: 5173, address: nil))
    }

    @Test func theWireShape() throws {
        let line = String(decoding: try LineCodec.encode(ClientMessage.watchPorts(sessionId: "s-1")), as: UTF8.self)
        #expect(line == #"{"watchPorts":{"sessionId":"s-1"}}"# + "\n")
        let json = #"{"ports":{"sessionId":"s-1","ports":[{"sessionId":"s-1","port":4321,"processName":"node","address":"*"}]}}"#
        let decoded = try LineCodec.decode(ServerMessage.self, from: Data(json.utf8))
        #expect(decoded == .ports(sessionId: "s-1", ports: [
            SessionPort(sessionId: "s-1", port: 4321, processName: "node", address: .any),
        ]))
    }

    @Test func anUnknownAddressIsRefused() {
        let json = #"{"sessionId":"s-1","port":4321,"processName":"node","address":"0.0.0.0"}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SessionPort.self, from: Data(json.utf8)) }
    }

    @Test func forwardTargets() {
        #expect(ListenAddress.loopbackV4.forwardTarget == "127.0.0.1")
        #expect(ListenAddress.any.forwardTarget == "127.0.0.1")
        #expect(ListenAddress.loopbackV6.forwardTarget == "[::1]")
    }

    @Test func idsAndRange() {
        #expect(port.id == "s-1:4321")
        #expect(SessionPort.isValid(port: 1024))
        #expect(SessionPort.isValid(port: 65535))
        #expect(!SessionPort.isValid(port: 1023))
        #expect(!SessionPort.isValid(port: 65536))
    }
}
