import CryptoKit
import Foundation
import MCProtocol
import Testing
@testable import MCRelayKit

/// W4-SEC2: the relay passes the approval key its `authorized_keys` line names to the host,
/// and refuses a line whose key is malformed.
struct RelayPresenceTests {
    @Test func theLinesApprovalKeyGoesIntoTheHello() throws {
        let presence = PresenceKeyText.encode(P256.Signing.PrivateKey().publicKey.rawRepresentation)
        let config = try #require(RelayConfig(arguments: ["--socket", "/s/control.sock", "--presence", presence]))
        #expect(config.presenceKey == presence)
        let hello = try LineCodec.decode(ClientMessage.self, from: try #require(Relay.hello(config: config, connection: nil)))
        #expect(hello == .relayHello(address: "unknown", keyFingerprint: nil, presenceKey: presence))
        #expect(RelayConfig(arguments: ["--socket", "/s"])?.presenceKey == nil)
    }

    @Test func aMalformedOrRepeatedApprovalKeyIsRefused() {
        let presence = PresenceKeyText.encode(P256.Signing.PrivateKey().publicKey.rawRepresentation)
        #expect(RelayConfig(arguments: ["--socket", "/s", "--presence", "nope"]) == nil)
        #expect(RelayConfig(arguments: ["--socket", "/s", "--presence", presence, "--presence", presence]) == nil)
    }
}
