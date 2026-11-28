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

    @Test func stopErrorsMapToLoginLimitOrError() {
        #expect(AttentionPush.kind(forStopError: "authentication_failed") == .loginRequired)
        #expect(AttentionPush.kind(forStopError: "oauth_org_not_allowed") == .loginRequired)
        #expect(AttentionPush.kind(forStopError: "rate_limit") == .limitReached)
        #expect(AttentionPush.kind(forStopError: "billing_error") == .limitReached)
        #expect(AttentionPush.kind(forStopError: "account_on_hold") == .limitReached)
        #expect(AttentionPush.kind(forStopError: "model_not_found") == .errored)
        #expect(AttentionPush.kind(forStopError: nil) == .errored)
    }

    @Test func headlinesNameTheProjectAndKindOnly() {
        let lines = AttentionKind.allCases.map { AttentionPush.headline($0, project: "demo") }
        #expect(lines.allSatisfy { $0.hasPrefix("demo ") })
        #expect(AttentionPush.headline(.question, project: "demo") == "demo needs you")
        #expect(AttentionPush.headline(.approval, project: "demo") == "demo needs you")
        #expect(AttentionPush.headline(.finished, project: "demo") == "demo finished its turn")
        #expect(Set(lines).count == AttentionKind.allCases.count - 1)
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

    @Test func stopPushesAFinishedTurnOnlyWhenTurnedOn() async throws {
        let off = try EngineHarness()
        defer { off.cleanup() }
        try off.addSession()
        _ = await off.engine.handleHook(off.event(.stop))
        try await Task.sleep(for: .milliseconds(30))
        #expect(off.poster.posted.isEmpty)

        let on = try await harness(kinds: [.finished])
        defer { on.cleanup() }
        try on.addSession()
        _ = await on.engine.handleHook(on.event(.stop))
        #expect(await eventually { on.poster.posted == ["demo finished its turn"] })
    }

    @Test func stopFailurePushesLoginLimitOrErrorByItsErrorValue() async throws {
        let h = try await harness(kinds: [.errored, .loginRequired, .limitReached])
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        try h.addSession(id: "s-2")
        try h.addSession(id: "s-3")
        _ = await h.engine.handleHook(h.event(.stopFailure, session: "s-1", payload: ["error": .string("rate_limit")]))
        _ = await h.engine.handleHook(h.event(.stopFailure, session: "s-2", payload: ["error": .string("authentication_failed")]))
        _ = await h.engine.handleHook(h.event(.stopFailure, session: "s-3"))
        #expect(await eventually { h.poster.posted.count == 3 })
        #expect(Set(h.poster.posted) == [
            "demo hit a usage limit", "demo needs you to log in", "demo stopped with an error",
        ])
    }

    @Test func repeatedFailuresOfOneSessionPushOnceInTwoMinutes() async throws {
        let h = try await harness(kinds: [.errored])
        defer { h.cleanup() }
        try h.addSession()
        _ = await h.engine.handleHook(h.event(.stopFailure))
        _ = await h.engine.handleHook(h.event(.stop))
        _ = await h.engine.handleHook(h.event(.stopFailure))
        try await Task.sleep(for: .milliseconds(30))
        #expect(h.poster.posted == ["demo stopped with an error"])
        h.clock.advance(by: 121)
        _ = await h.engine.handleHook(h.event(.stop))
        _ = await h.engine.handleHook(h.event(.stopFailure))
        #expect(await eventually { h.poster.posted.count == 2 })
    }

    @Test func aSessionThatNeedsItsTerminalPushesWhenTurnedOn() async throws {
        let h = try await harness(kinds: [.needsTerminal])
        defer { h.cleanup() }
        try h.addSession()
        await h.engine.setNeedsTerminal(true, for: "s-1")
        #expect(await eventually { h.poster.posted == ["demo needs its terminal"] })
        await h.engine.setNeedsTerminal(false, for: "s-1")
        try await Task.sleep(for: .milliseconds(30))
        #expect(h.poster.posted.count == 1)
    }

    @Test func aStopForAnUnknownSessionPushesNothing() async throws {
        let h = try await harness(kinds: Set(AttentionKind.allCases))
        defer { h.cleanup() }
        _ = await h.engine.handleHook(h.event(.stop, session: "ghost"))
        _ = await h.engine.handleHook(h.event(.stopFailure, session: "ghost"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(h.poster.posted.isEmpty)
    }
}
