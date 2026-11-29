import CryptoKit
import Foundation
import Testing
@testable import MCProtocol

/// W4-SEC2: what a presence proof signs, how the key travels, and that the new fields are
/// optional on the wire.
struct PresenceProtocolTests {
    @Test func everyStatementSignsDifferentBytes() {
        let at = Date(timeIntervalSince1970: 1_800_000_000.7)
        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-000000000001")!
        let approve = PresenceStatement.approve(id: id, detailHash: PresenceStatement.hash("git push"))
        #expect(String(decoding: approve.message(signedAt: at), as: UTF8.self)
            == "mc-presence-1|approve|0a1b2c3d-0000-4000-8000-000000000001|\(PresenceStatement.hash("git push"))|1800000000")
        let messages = [
            approve,
            .approve(id: id, detailHash: PresenceStatement.hash("git push --force")),
            .start(projectPath: "/p", mode: .bypass), .start(projectPath: "/p", mode: .acceptEdits),
            .start(projectPath: "/q", mode: .bypass), .trust(sessionId: "s-1"), .trust(sessionId: "s-2"),
            .openInTerminal(sessionId: "s-1", interrupt: false), .openInTerminal(sessionId: "s-2", interrupt: false),
            .openInTerminal(sessionId: "s-1", interrupt: true),
            .returnFromTerminal(sessionId: "s-1"), .returnFromTerminal(sessionId: "s-2"),
        ].map { $0.message(signedAt: at) }
        #expect(Set(messages).count == messages.count)
        // Opening a terminal never signs the same bytes as trusting the folder.
        #expect(String(decoding: PresenceStatement.openInTerminal(sessionId: "s-1", interrupt: true).message(signedAt: at), as: UTF8.self)
            == "mc-presence-1|terminal|interrupt|\(PresenceStatement.hash("s-1"))|1800000000")
        // Closing a terminal never signs the same bytes as opening one.
        #expect(String(decoding: PresenceStatement.returnFromTerminal(sessionId: "s-1").message(signedAt: at), as: UTF8.self)
            == "mc-presence-1|terminal-return|\(PresenceStatement.hash("s-1"))|1800000000")
        #expect(approve.message(signedAt: at) != approve.message(signedAt: at.addingTimeInterval(1)))
        let record = DecisionRecord(
            id: id, sessionId: "s", requestId: "r", toolName: "Bash", headline: "h", detail: "git push", status: .pending,
            decidedBy: nil, reason: nil, createdAt: at, decidedAt: nil)
        #expect(PresenceStatement.approve(record) == approve)
        // Notes are signed with the detail: a proof for the plain command never fits the
        // one in the background, nor a command that only says so.
        func noted(_ detail: String, _ notes: [String]) -> PresenceStatement {
            .approve(DecisionRecord(
                id: id, sessionId: "s", requestId: "r", toolName: "Bash", headline: "h", detail: detail, status: .pending,
                decidedBy: nil, reason: nil, createdAt: at, decidedAt: nil, notes: notes))
        }
        let variants = [
            noted("git push", []), noted("git push", ["in background"]), noted("git push  · in background", []),
            noted("git push", ["in background", "timeout 5 s"]), noted("git push", ["in backgroundtimeout 5 s"]),
        ]
        #expect(variants[0] == approve)
        #expect(Set(variants.map { $0.message(signedAt: at) }).count == variants.count)
    }

    @Test func keysTravelAsStrictBase64URL() {
        let raw = P256.Signing.PrivateKey().publicKey.rawRepresentation
        let text = PresenceKeyText.encode(raw)
        #expect(text.count == PresenceKeyText.length)
        #expect(PresenceKeyText.decode(text) == raw)
        for bad in ["", "abc", String(repeating: "_", count: 86), text + "A", String(text.dropLast()) + "=", text.replacingOccurrences(of: text.prefix(1), with: "'")] {
            #expect(PresenceKeyText.decode(bad) == nil, "\(bad)")
        }
    }

    @Test func theNewFieldsAreOptionalOnTheWire() throws {
        let id = UUID()
        let old = Data(#"{"decide":{"id":"\#(id.uuidString)","verdict":"allow","message":null}}"#.utf8)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: old) == .decide(id: id, verdict: .allow, message: nil))
        let hello = Data(#"{"relayHello":{"address":"100.64.0.9","keyFingerprint":null}}"#.utf8)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: hello) == .relayHello(address: "100.64.0.9", keyFingerprint: nil))
        let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: 5), signature: Data([1, 2]))
        let signed = ClientMessage.answerTrustPrompt(sessionId: "s", trust: true, proof: proof)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(signed)) == signed)
    }
}
