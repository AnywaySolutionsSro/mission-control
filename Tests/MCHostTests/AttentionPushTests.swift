import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// G6: phone pushes per attention kind, with the same toggles as the Mac and headline-only text.
@Suite struct AttentionPushConfigTests {
    let base = NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "mc-topic")

    @Test func aConfigWithoutKindsPushesTheDefaults() {
        #expect(base.kinds == nil)
        #expect(base.pushKinds == [.approval, .question, .errored, .loginRequired])
        #expect(NtfyConfig.defaultPushKinds == base.pushKinds)
        #expect(base.pushes(.approval))
        #expect(!base.pushes(.finished))
    }

    @Test func chosenKindsAreStoredInAStableOrderAndUnknownNamesIgnored() throws {
        let edited = base.with(pushKinds: [.stuck, .finished, .approval])
        #expect(edited.kinds == ["approval", "finished", "stuck"])
        #expect(edited.pushes(.stuck))
        #expect(!edited.pushes(.question))
        var future = base
        future.kinds = ["finished", "fromANewerVersion"]
        #expect(future.pushKinds == [.finished])
        #expect(base.with(pushKinds: []).pushKinds.isEmpty)
    }

    @Test func anOlderConfigFileWithoutKindsStillLoads() throws {
        let json = #"{"server":"https://ntfy.sh","topic":"mc-abc","enabled":true}"#
        let config = try JSONDecoder().decode(NtfyConfig.self, from: Data(json.utf8))
        #expect(config.kinds == nil)
        #expect(config.pushKinds == NtfyConfig.defaultPushKinds)
        let roundTrip = try JSONDecoder().decode(NtfyConfig.self, from: JSONEncoder().encode(base.with(pushKinds: [.stuck])))
        #expect(roundTrip.pushKinds == [.stuck])
    }

    @Test func headlinesNameTheProjectAndKindOnly() {
        let lines = AttentionKind.allCases.map { AttentionPush.headline($0, project: "demo") }
        #expect(lines.allSatisfy { $0.hasPrefix("demo ") })
        #expect(AttentionPush.headline(.question, project: "demo") == "demo needs you")
        #expect(AttentionPush.headline(.approval, project: "demo") == "demo needs you")
        #expect(AttentionPush.headline(.finished, project: "demo") == "demo finished its turn")
        #expect(Set(lines).count == AttentionKind.allCases.count - 1)
        #expect(AttentionPush.headline(.limitReached, project: "demo") == "demo hit a usage limit")
    }

    @Test func theGateNeverHoldsBackApprovalsButCoalescesTheRest() {
        var gate = PushGate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let r1 = gate.admit(.approval, sessionId: "s", at: now)
        #expect(r1)
        let r2 = gate.admit(.approval, sessionId: "s", at: now)
        #expect(r2)
        let r3 = gate.admit(.errored, sessionId: "s", at: now)
        #expect(r3)
        let r4 = gate.admit(.errored, sessionId: "s", at: now.addingTimeInterval(30))
        #expect(!r4)
    }

    @Test func theNotifierSkipsKindsTheUserTurnedOff() async {
        let poster = PostRecorder()
        let notifier = NtfyNotifier(config: base.with(pushKinds: [.finished]), http: poster, log: { _ in })
        await notifier.notify(.errored, headline: "demo stopped with an error")
        await notifier.notify(.finished, headline: "demo finished its turn")
        #expect(poster.posted == ["demo finished its turn"])
    }
}

@Suite struct AttentionPushEngineTests {
    /// The harness's engine, pushing exactly `kinds`.
    func harness(kinds: Set<AttentionKind>) async throws -> EngineHarness {
        let h = try EngineHarness()
        var config = h.config
        config.ntfy = config.ntfy.with(pushKinds: kinds)
        await h.engine.reconfigure(config, notifier: NtfyNotifier(config: config.ntfy, http: h.poster, log: { _ in }))
        return h
    }

    /// The engine pushes a kind only when the user turned it on, and coalesces each
    /// session's pushes of one kind for two minutes.
    @Test func aKindPushesOnlyWhenTurnedOnAndOncePerWindow() async throws {
        let off = try EngineHarness()
        defer { off.cleanup() }
        let offSession = try off.addSession()
        await off.engine.notify(.finished, session: offSession)
        try await Task.sleep(for: .milliseconds(30))
        #expect(off.poster.posted.isEmpty)

        let h = try await harness(kinds: [.errored, .loginRequired, .limitReached])
        defer { h.cleanup() }
        let session = try h.addSession()
        await h.engine.notify(.limitReached, session: session)
        await h.engine.notify(.loginRequired, session: session)
        await h.engine.notify(.errored, session: session)
        await h.engine.notify(.errored, session: session)
        await h.engine.notify(.finished, session: session)
        #expect(await eventually { h.poster.posted.count == 3 })
        try await Task.sleep(for: .milliseconds(30))
        #expect(Set(h.poster.posted) == ["demo hit a usage limit", "demo needs you to log in", "demo stopped with an error"])
        h.clock.advance(by: 121)
        await h.engine.notify(.errored, session: session)
        #expect(await eventually { h.poster.posted.count == 4 })
    }
}
