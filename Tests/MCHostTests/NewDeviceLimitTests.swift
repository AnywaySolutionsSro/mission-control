import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private let fingerprint = "SHA256:" + String(repeating: "k", count: 43)

/// W4-SEC2 (R1 G5-4): new-device registrations are rate limited and the table is capped,
/// so a burst of made-up devices neither grows `clients` without bound nor floods the phone.
struct NewDeviceLimitTests {
    @Test func aBurstOfNewDevicesIsCutOffAfterTheLimitWithOneWarning() async throws {
        let logged = Mutex<[String]>([])
        let h = try EngineHarness(log: { line in logged.withLock { $0.append(line) } })
        defer { h.cleanup() }
        for index in 0..<50 {
            await h.engine.noteClient(address: "100.64.0.\(index)", keyFingerprint: fingerprint)
        }
        #expect(await h.engine.clients().count == NewDeviceLimiter.maxPerWindow)
        let expected = Array(repeating: HostEngine.newClientHeadline, count: NewDeviceLimiter.maxPerWindow)
            + [HostEngine.manyNewClientsHeadline]
        #expect(await eventually { h.poster.posted.count == expected.count })
        #expect(h.poster.posted.sorted() == expected.sorted())
        #expect(logged.withLock { $0.filter { $0.contains("too many new devices") }.count } == 50 - NewDeviceLimiter.maxPerWindow)

        // A device already known still reconnects and is counted.
        await h.engine.noteClient(address: "100.64.0.0", keyFingerprint: fingerprint)
        #expect(await h.engine.clients().first { $0.address == "100.64.0.0" }?.connections == 2)

        // An hour later new devices are recorded again, and the next flood warns again.
        h.clock.advance(by: NewDeviceLimiter.window + 1)
        await h.engine.noteClient(address: "100.64.1.1", keyFingerprint: fingerprint)
        #expect(await h.engine.clients().count == NewDeviceLimiter.maxPerWindow + 1)
        for index in 2..<20 {
            await h.engine.noteClient(address: "100.64.1.\(index)", keyFingerprint: fingerprint)
        }
        #expect(await eventually { h.poster.posted.filter { $0 == HostEngine.manyNewClientsHeadline }.count == 2 })
    }

    @Test func theLimiterCountsOnlyTheLastWindow() {
        var limiter = NewDeviceLimiter()
        let start = Date(timeIntervalSince1970: 1_000)
        for second in 0..<NewDeviceLimiter.maxPerWindow {
            #expect(limiter.admit(at: start.addingTimeInterval(Double(second))) == .record)
        }
        #expect(limiter.admit(at: start.addingTimeInterval(10)) == .refuse(warn: true))
        #expect(limiter.admit(at: start.addingTimeInterval(11)) == .refuse(warn: false))
        // The first admission falls out of the window: one more is recorded.
        #expect(limiter.admit(at: start.addingTimeInterval(NewDeviceLimiter.window + 0.5)) == .record)
        #expect(limiter.admit(at: start.addingTimeInterval(NewDeviceLimiter.window + 0.6)) == .refuse(warn: false))
    }

    @Test func theTableKeepsTheMostRecentlySeenDevices() throws {
        let store = try Store(path: ":memory:")
        let start = Date(timeIntervalSince1970: 1_000)
        for index in 0..<(Store.maxClients + 5) {
            _ = try store.recordClient(
                address: "10.0.\(index / 256).\(index % 256)", keyFingerprint: nil, at: start.addingTimeInterval(Double(index)))
        }
        let kept = try store.clients()
        #expect(kept.count == Store.maxClients)
        #expect(!kept.contains { $0.address == "10.0.0.0" })
        #expect(kept.first?.address == "10.0.1.248")
        #expect(try store.isKnownClient(address: "10.0.1.248", keyFingerprint: nil))
        #expect(try !store.isKnownClient(address: "10.0.0.0", keyFingerprint: nil))
    }
}
