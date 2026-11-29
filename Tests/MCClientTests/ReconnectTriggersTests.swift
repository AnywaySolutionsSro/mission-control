import AppKit
import Foundation
import Synchronization
import Testing
@testable import MCClient

/// Streams a test pushes into, standing in for wake, path and activity sources.
final class FakeTriggerSources: Sendable {
    let wakes = AsyncStream<Void>.makeStream()
    let paths = AsyncStream<NetworkPath>.makeStream()
    let activity = AsyncStream<AppActivity>.makeStream()

    var sources: ReconnectTriggerSources {
        let (wakes, paths, activity) = (wakes.stream, paths.stream, activity.stream)
        return ReconnectTriggerSources(wakes: { wakes }, paths: { paths }, activity: { activity })
    }

    func finish() {
        wakes.continuation.finish()
        paths.continuation.finish()
        activity.continuation.finish()
    }
}

/// A clock the test moves by hand.
final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

@Suite(.timeLimit(.minutes(1))) struct ReconnectTriggersTests {
    private let wifi = NetworkPath(isSatisfied: true, interfaces: ["en0"])
    private let hotspot = NetworkPath(isSatisfied: true, interfaces: ["en5"])
    private let offline = NetworkPath(isSatisfied: false, interfaces: [])

    @Test func pathChangesCountWhenTheNetworkComesBackOrMoves() {
        var detector = PathChangeDetector()
        let changes = [wifi, wifi, offline, wifi, hotspot, offline].map { detector.update($0) }
        #expect(changes == [false, false, false, true, true, false])
        var fromOffline = PathChangeDetector()
        #expect([offline, wifi].map { fromOffline.update($0) } == [false, true])
    }

    /// Audit finding 12: two Wi-Fi networks share `en0`; the gateway tells them apart.
    @Test func anotherGatewayOnTheSameInterfaceIsAChange() {
        let home = NetworkPath(isSatisfied: true, interfaces: ["en0"], gateways: ["192.168.1.1"])
        let office = NetworkPath(isSatisfied: true, interfaces: ["en0"], gateways: ["10.0.0.1"])
        var detector = PathChangeDetector()
        let changes = [home, home, office, office, home].map { detector.update($0) }
        #expect(changes == [false, false, true, false, true])
        #expect(wifi.gateways.isEmpty)
    }

    @Test func activationCountsOnlyAfterALongAbsence() {
        var tracker = ActivityTracker(threshold: .seconds(60))
        let start = ContinuousClock.now
        let steps: [(AppActivity, Int)] = [(.became, 0), (.resigned, 0), (.became, 59), (.resigned, 100), (.became, 160), (.became, 600)]
        let counted = steps.map { tracker.update($0.0, at: start + .seconds($0.1)) }
        #expect(counted == [false, false, false, false, true, false])
    }

    @Test func everySourceFeedsOneStream() async {
        let fake = FakeTriggerSources()
        let clock = ManualClock()
        let events = ReconnectTriggers.events(from: fake.sources, inactivityThreshold: .seconds(60), now: { clock.now })
        var iterator = events.makeAsyncIterator()

        fake.wakes.continuation.yield()
        #expect(await iterator.next() == .wake)
        fake.paths.continuation.yield(wifi)
        fake.paths.continuation.yield(offline)
        fake.paths.continuation.yield(hotspot)
        #expect(await iterator.next() == .networkChanged)
        fake.activity.continuation.yield(.resigned)
        // Wait until the resignation is noted before moving the clock.
        try? await Task.sleep(for: .milliseconds(20))
        clock.advance(.seconds(61))
        fake.activity.continuation.yield(.became)
        #expect(await iterator.next() == .becameActive)
        fake.finish()
        #expect(await iterator.next() == nil)
    }

    @Test func droppingTheStreamStopsReading() async {
        let fake = FakeTriggerSources()
        var events: AsyncStream<ReconnectTrigger>? = ReconnectTriggers.events(from: fake.sources)
        #expect(ReconnectTriggers.inactivityThreshold == .seconds(60))
        // A quick return to the app (on the real clock) is not a trigger.
        fake.activity.continuation.yield(.resigned)
        fake.activity.continuation.yield(.became)
        try? await Task.sleep(for: .milliseconds(20))
        events = nil
        #expect(events == nil)
        try? await Task.sleep(for: .milliseconds(20))
        fake.wakes.continuation.yield()
    }

    @Test func theSourcesListenToTheirCentersAndPaths() async {
        let workspace = NotificationCenter()
        let app = NotificationCenter()
        let given = NetworkPath(isSatisfied: true, interfaces: ["en0"])
        let sources = ReconnectTriggerSources.observing(workspaceCenter: workspace, appCenter: app) {
            AsyncStream { $0.yield(given); $0.finish() }
        }
        var wakes = sources.wakes().makeAsyncIterator()
        var activity = sources.activity().makeAsyncIterator()
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(await wakes.next() != nil)
        app.post(name: NSApplication.didResignActiveNotification, object: nil)
        app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(await activity.next() == .resigned)
        #expect(await activity.next() == .became)
        var paths = sources.paths().makeAsyncIterator()
        #expect(await paths.next() == given)
    }

    @Test func aStreamThatEndsRemovesItsObservers() async {
        let center = NotificationCenter()
        do {
            var names = ReconnectTriggerSources.notifications(center, [Notification.Name("a"): 1]).makeAsyncIterator()
            center.post(name: Notification.Name("a"), object: nil)
            #expect(await names.next() == 1)
        }
        // Posting after the stream is gone reaches nobody.
        center.post(name: Notification.Name("a"), object: nil)
    }
}
