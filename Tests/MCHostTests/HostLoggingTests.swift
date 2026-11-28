import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-LIVE: the host log tells what happened — hooks by kind, clients coming and going,
/// sessions starting, changing status and going — without payloads.
@Suite struct HostLoggingTests {
    @Test func hooksAreLoggedByKindWithoutTheirPayload() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        _ = await h.engine.handleHook(h.event(.userPromptSubmit, payload: ["prompt": .string("secret plans")]))
        _ = await h.engine.handleHook(h.event(.statusLine))
        #expect(lines.all.contains("host: hook userPromptSubmit from session s-1"))
        #expect(!lines.all.contains { $0.contains("StatusLine") || $0.contains("statusLine") })
        #expect(!lines.all.contains { $0.contains("secret plans") })
    }

    @Test func aSessionIdOfAnotherShapeIsNotLogged() {
        #expect(HostEngine.loggable("1f0c-ab") == "1f0c-ab")
        #expect(HostEngine.loggable("evil\nline") == "(unrecognised id)")
        #expect(HostEngine.loggable("é") == "(unrecognised id)")
        #expect(HostEngine.loggable(String(repeating: "a", count: 65)) == "(unrecognised id)")
    }

    @Test func statusChangesAreLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        _ = await h.engine.handleHook(h.event(.stop))
        #expect(lines.all.contains("host: session s-1 working → idle"))
    }

    @Test func clientsComingAndGoingAreLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        let local = await h.subscribe()
        let remote = await h.subscribe(remote: true)
        #expect(lines.all.contains("host: a local client subscribed; 1 subscribed"))
        #expect(lines.all.contains("host: a remote client subscribed; 2 subscribed"))
        remote.cancel()
        #expect(await eventually { lines.all.contains("host: a remote client left; 1 subscribed") })
        local.cancel()
        #expect(await eventually { lines.all.contains("host: a local client left; 0 subscribed") })
    }

    @Test func aRetiredSessionIsLoggedAsRemoved() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .idle)
        #expect(await h.engine.handle(.retire(sessionId: "s-1")).isEmpty)
        #expect(lines.all.contains("host: session s-1 removed"))
    }
}
