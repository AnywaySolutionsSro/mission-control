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

    /// What an approval asks beyond "allow once" is signed with it: a proof for one scope,
    /// mode or set of form values never fits another, and a plain approval signs as it
    /// always did (an older laptop's proof still verifies).
    @Test func anApprovalSignsItsScopeModeAndFormValues() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-000000000001")!
        let record = DecisionRecord(
            id: id, sessionId: "s", requestId: "r", toolName: "Bash", headline: "h", detail: "git push", status: .pending,
            decidedBy: nil, reason: nil, createdAt: at, decidedAt: nil, notes: ["in background"])
        let plain = PresenceStatement.approve(record)
        #expect(PresenceStatement.approve(record, scope: .once) == plain)
        #expect(plain == .approve(id: id, detailHash: PresenceStatement.hash("git push\u{0}in background")))
        let variants: [PresenceStatement] = [
            plain,
            .approve(record, scope: .session),
            .approve(record, switchMode: .acceptEdits), .approve(record, switchMode: .rules), .approve(record, switchMode: .bypass),
            .approve(record, scope: .session, switchMode: .acceptEdits),
            .approve(record, form: [:]), .approve(record, form: ["name": .string("a")]), .approve(record, form: ["name": .string("b")]),
            .approve(record, form: ["name": .string("a"), "n": .number(1)]), .approve(record, form: ["nam": .string("ea")]),
            .approve(record, scope: .session, form: ["name": .string("a")]),
            .approve(record, form: ["x": .number(.nan)]),
        ]
        #expect(Set(variants.map { $0.message(signedAt: at) }).count == variants.count)
        // The order values were filled in does not matter; values that cannot be written do
        // not hash like any that can.
        let (a, b): (JSONValue, JSONValue) = (.number(1), .array([.bool(true), .null]))
        #expect(PresenceStatement.formHash(["a": a, "b": b]) == PresenceStatement.formHash(["b": b, "a": a]))
        #expect(PresenceStatement.formHash(["a": a, "b": b]) != PresenceStatement.formHash(["a": b, "b": a]))
        #expect(PresenceStatement.formHash(["x": .number(.infinity)]) == PresenceStatement.unreadableForm)
        // The signed JSON of a draft, a brief or a command sorts its keys; what cannot be
        // written is signed as the fallback the caller names.
        #expect(PresenceStatement.sortedJSON(["b": 1, "a": 2], or: "x") == #"{"a":2,"b":1}"#)
        #expect(PresenceStatement.sortedJSON(["a": Double.nan], or: "x") == "x")
        // No detail or note can pass for the extras: they start after bytes no card shows.
        let forged = DecisionRecord(
            id: id, sessionId: "s", requestId: "r", toolName: "Bash", headline: "h", detail: "git push", status: .pending,
            decidedBy: nil, reason: nil, createdAt: at, decidedAt: nil, notes: ["in background", "extras", "session", "", ""])
        #expect(PresenceStatement.approve(forged) != .approve(record, scope: .session))
    }

    @Test func switchingAModeSignsTheSessionAndTheMode() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let bypass = PresenceStatement.setMode(sessionId: "s-1", mode: .bypass)
        #expect(String(decoding: bypass.message(signedAt: at), as: UTF8.self)
            == "mc-presence-1|mode|bypass|\(PresenceStatement.hash("s-1"))|1800000000")
        let others: [PresenceStatement] = [
            .setMode(sessionId: "s-2", mode: .bypass), .setMode(sessionId: "s-1", mode: .acceptEdits),
            .start(projectPath: "s-1", mode: .bypass), .trust(sessionId: "s-1"),
        ]
        #expect(!others.map { $0.message(signedAt: at) }.contains(bypass.message(signedAt: at)))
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

/// SEC1: the attach and note statements, and a start bound to what runs.
struct BoundPresenceProtocolTests {
    let at = Date(timeIntervalSince1970: 1_800_000_000.7)
    let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-000000000001")!

    @Test func eachNewStatementSignsItsOwnBytes() {
        let h = PresenceStatement.hash
        let lines = [
            PresenceStatement.attach(window: "login-claude"), .addNote(projectPath: "/p", text: "a"),
            .editNote(id: id, text: "a"), .confirmNote(id: id), .deleteNote(projectPath: "/p", id: id),
        ].map { String(decoding: $0.message(signedAt: at), as: UTF8.self) }
        #expect(lines == [
            "mc-presence-1|terminal-attach|\(h("login-claude"))|1800000000",
            "mc-presence-1|note-add|\(h("/p"))|\(h("a"))|1800000000",
            "mc-presence-1|note-edit|0a1b2c3d-0000-4000-8000-000000000001|\(h("a"))|1800000000",
            "mc-presence-1|note-confirm|0a1b2c3d-0000-4000-8000-000000000001|1800000000",
            "mc-presence-1|note-delete|\(h("/p"))|0a1b2c3d-0000-4000-8000-000000000001|1800000000",
        ])
        #expect(PresenceStatement.attach(window: "a") != .attach(window: "b"))
        #expect(PresenceStatement.addNote(projectPath: "/p", text: "a") != .addNote(projectPath: "/p", text: "b"))
    }

    @Test func aBoundStartFitsOnlyItsAgentPromptAndConversation() {
        func start(_ agent: AgentKind = .claude, _ prompt: String? = nil, _ conversation: String? = nil) -> Data {
            PresenceStatement.start(projectPath: "/p", mode: .bypass, agent: agent, prompt: prompt, conversationId: conversation)
                .message(signedAt: at)
        }
        let all = [
            start(), start(.codex), start(.claude, "A"), start(.claude, "B"), start(.claude, ""), start(.claude, nil, "c1"),
            start(.claude, nil, "c2"), start(.claude, "c1"), PresenceStatement.start(projectPath: "/p", mode: .bypass).message(signedAt: at),
        ]
        #expect(Set(all).count == all.count)
        #expect(String(decoding: start(), as: UTF8.self).hasPrefix("mc-presence-1|start-bound|bypass|"))
        // The old form, for an older host, is unchanged.
        #expect(String(decoding: PresenceStatement.start(projectPath: "/p", mode: .bypass).message(signedAt: at), as: UTF8.self)
            == "mc-presence-1|start|bypass|\(PresenceStatement.hash("/p"))|1800000000")
    }

    @Test func theAttachCommandCarriesTheTimeAndTheSignature() {
        let proof = PresenceProof(signedAt: at, signature: Data([0xFB, 0xFF, 0x01]))
        #expect(proof.relayAttachCommand(window: "demo") == "attach demo 1800000000 -_8B")
        #expect(HostFeature.current.contains(.boundPresence))
    }
}
