import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-LIVE: the host log tells what happened — clients coming and going, sessions starting,
/// changing status and going — without payloads.
@Suite struct HostLoggingTests {
    @Test func statusChangesAreLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        #expect(await h.engine.setStatus(of: "s-1", to: .idle)?.status == .working)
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
