import Foundation
import IOKit.pwr_mgt
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Records assertions instead of creating them; `refuse` makes macOS say no.
final class RecordingAssertions: PowerAssertions {
    private let state = Mutex<(next: UInt32, held: Set<UInt32>, created: Int, refuse: Bool)>((1, [], 0, false))

    var held: Set<UInt32> { state.withLock { $0.held } }
    var created: Int { state.withLock { $0.created } }

    func refuse(_ refuse: Bool) { state.withLock { $0.refuse = refuse } }

    func create(reason: String) -> UInt32? {
        state.withLock { state in
            guard !state.refuse else { return nil }
            let id = state.next
            state.next += 1
            state.created += 1
            state.held.insert(id)
            return id
        }
    }

    func release(_ id: UInt32) {
        _ = state.withLock { $0.held.remove(id) }
    }
}

@Suite struct KeepAwakeTests {
    static func session(_ id: String, _ status: SessionStatus) -> SessionInfo {
        SessionInfo(id: id, name: "demo-" + id, projectPath: "/p", status: status, lastActivity: Date(), task: nil)
    }

    @Test func holdsOneAssertionOnlyWhileEnabledAndBusy() async {
        let assertions = RecordingAssertions()
        let awake = KeepAwake(assertions: assertions, enabled: true)
        await awake.setBusy(true)
        await awake.setBusy(true)
        #expect(await awake.isHolding)
        #expect(assertions.created == 1)
        await awake.setEnabled(false)
        #expect(assertions.held.isEmpty)
        await awake.setEnabled(true)
        #expect(assertions.held.count == 1)
        await awake.setBusy(false)
        #expect(assertions.held.isEmpty)
        #expect(!(await awake.isHolding))
    }

    @Test func aRefusedAssertionIsLoggedAndRetriedLater() async {
        let assertions = RecordingAssertions()
        assertions.refuse(true)
        let lines = Mutex<[String]>([])
        let awake = KeepAwake(assertions: assertions, enabled: true, log: { line in lines.withLock { $0.append(line) } })
        await awake.setBusy(true)
        #expect(!(await awake.isHolding))
        #expect(lines.withLock { $0 } == ["host: macOS refused the keep-awake assertion"])
        assertions.refuse(false)
        await awake.setBusy(true)
        #expect(await awake.isHolding)
        let quiet = RecordingAssertions()
        quiet.refuse(true)
        let silent = KeepAwake(assertions: quiet, enabled: true)
        await silent.setBusy(true)
        #expect(!(await silent.isHolding))
    }

    @Test func followsTheEngineStreamAndLetsGoAtItsEnd() async {
        let assertions = RecordingAssertions()
        let awake = KeepAwake(assertions: assertions, enabled: true)
        let (stream, input) = AsyncStream.makeStream(of: ServerMessage.self)
        let following = Task { await awake.follow(stream) }
        input.yield(.event(seq: 1, .snapshot(sessions: [Self.session("a", .idle)], pending: [])))
        input.yield(.error("ignored"))
        input.yield(.event(seq: 2, .sessionUpdated(Self.session("a", .working))))
        #expect(await eventually { await awake.isHolding })
        input.yield(.event(seq: 3, .sessionRemoved(id: "a")))
        #expect(await eventually { !(await awake.isHolding) })
        input.yield(.event(seq: 4, .sessionUpdated(Self.session("b", .waitingOnMe))))
        #expect(await eventually { await awake.isHolding })
        input.finish()
        await following.value
        #expect(assertions.held.isEmpty)
    }

    @Test func activityCountsWorkingAndWaitingSessions() {
        var activity = SessionActivity()
        let duplicate = [Self.session("a", .working), Self.session("a", .idle)]
        activity.apply(.event(seq: 1, .snapshot(sessions: duplicate, pending: [])))
        #expect(activity.statuses == ["a": .idle])
        #expect(!activity.isBusy)
        activity.apply(.event(seq: 2, .sessionUpdated(Self.session("b", .interrupted))))
        #expect(!activity.isBusy)
        activity.apply(.event(seq: 3, .sessionRemoved(id: "zz")))
        activity.apply(.event(seq: 4, .unknown))
        activity.apply(.event(seq: 5, .sessionUpdated(Self.session("b", .waitingOnMe))))
        #expect(activity.isBusy)
    }

    /// The live wrapper, without ever keeping this Mac awake: macOS refuses an unknown
    /// assertion type, and releasing an id that was never created does nothing.
    @Test func theIOKitWrapperRefusesAnUnknownType() {
        #expect(IOKitPowerAssertions().type == "PreventUserIdleSystemSleep")
        let bogus = IOKitPowerAssertions(type: "MissionControlNoSuchAssertionType")
        #expect(bogus.create(reason: "test") == nil)
        bogus.release(0)
        #expect(IOKitPowerAssertions.accepted(kIOReturnSuccess, id: 7) == 7)
        #expect(IOKitPowerAssertions.accepted(kIOReturnBadArgument, id: 7) == nil)
    }
}
