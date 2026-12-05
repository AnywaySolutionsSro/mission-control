import Foundation
import Testing
@testable import MCProtocol

/// G3: ping/pong, the snapshot's feature list, and tolerance of a newer peer's messages.
struct HeartbeatProtocolTests {
    private func line(_ json: String) -> Data { Data(json.utf8) }

    @Test func pingAndPongRoundTripWithAStableWireFormat() throws {
        let ping = try LineCodec.encode(ClientMessage.ping(nonce: 3))
        #expect(String(decoding: ping, as: UTF8.self) == #"{"ping":{"nonce":3}}"# + "\n")
        #expect(try LineCodec.decode(ClientMessage.self, from: ping) == .ping(nonce: 3))
        let pong = try LineCodec.encode(ServerMessage.pong(nonce: 3))
        #expect(String(decoding: pong, as: UTF8.self) == #"{"pong":{"nonce":3}}"# + "\n")
        #expect(try LineCodec.decode(ServerMessage.self, from: pong) == .pong(nonce: 3))
    }

    @Test func snapshotsAnnounceTheHostsFeatures() throws {
        let data = try LineCodec.encode(ServerMessage.event(seq: 1, .snapshot(sessions: [], pending: [])))
        #expect(String(decoding: data, as: UTF8.self).contains(
            #""features":["adaptiveAck","agentUsage","assistantEdits","boundPresence","confirmsInput","folderTrust","grants","linkAck","mcpServers","mcpUseInOctopod","memoryView","messageAuthors","ping","runsProposedControls","signInTerminal","startOutcomes","structuredErrors","structuredSessions","supervisorAssistant","supervisorHelping","supervisorStreaming"]"#))
        #expect(HostFeature.announced(in: data) == HostFeature.current)
        #expect(HostFeature.current == [.ping, .linkAck, .adaptiveAck, .structuredErrors, .structuredSessions, .confirmsInput, .signInTerminal, .runsProposedControls,
                                        .supervisorAssistant, .assistantEdits, .grants, .memoryView, .supervisorStreaming,
                                        .supervisorHelping, .messageAuthors, .agentUsage, .mcpServers, .folderTrust, .startOutcomes,
                                        .mcpUseInOctopod, .boundPresence])
        // The field is ignored when decoding the event itself.
        #expect(try LineCodec.decode(ServerMessage.self, from: data) == .event(seq: 1, .snapshot(sessions: [], pending: [])))
    }

    @Test func anOlderHostAnnouncesNothingAndUnknownFeaturesAreSkipped() {
        #expect(HostFeature.announced(in: line(#"{"event":{"seq":1,"_1":{"snapshot":{"sessions":[],"pending":[]}}}}"#)) == [])
        #expect(HostFeature.announced(in: line(#"{"event":{"seq":1,"_1":{"snapshot":{"features":["warp","ping"]}}}}"#)) == [.ping])
        #expect(HostFeature.announced(in: line(#"{"event":{"seq":1,"_1":{"sessionRemoved":{"id":"x"}}}}"#)) == nil)
        #expect(HostFeature.announced(in: line(#"{"projects":[]}"#)) == nil)
    }

    @Test func decodeKnownSkipsANewerPeersMessage() throws {
        #expect(try LineCodec.decodeKnown(ServerMessage.self, from: line(#"{"teleport":{"to":"mars"}}"#)) == nil)
        #expect(try LineCodec.decodeKnown(ClientMessage.self, from: line(#"{"warp":{}}"#)) == nil)
        #expect(try LineCodec.decodeKnown(ServerMessage.self, from: line(#"{"pong":{"nonce":1}}"#)) == .pong(nonce: 1))
    }

    @Test(arguments: [
        "not json", "{}", "[]", "3", #"{"a":{},"b":{}}"#, #"{"pong":{"nonce":"x"}}"#, #"{"pong":5}"#,
    ])
    func decodeKnownStillRefusesMalformedLines(_ json: String) {
        #expect(throws: (any Error).self) { try LineCodec.decodeKnown(ServerMessage.self, from: line(json)) }
    }
}
