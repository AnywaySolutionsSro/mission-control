import Foundation

/// The time a broker goes by: when its agent last wrote, and how long to wait before the
/// next try. Injected, so a test moves it by hand.
public struct BrokerClock: Sendable {
    /// The time since some fixed moment. It never goes back.
    public var now: @Sendable () -> Duration
    /// Returns after the given time, or throws when its task is cancelled.
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(now: @escaping @Sendable () -> Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    /// A `SuspendingClock`: the time the Mac sleeps does not count.
    public static var live: BrokerClock {
        let clock = SuspendingClock()
        let start = clock.now
        return BrokerClock(now: { start.duration(to: clock.now) }, sleep: { try await clock.sleep(for: $0) })
    }
}

/// One broker's keep-awake assertion: the same one `KeepAwake` holds for the app.
struct BrokerPower: Sendable {
    /// An agent that wrote nothing for this long is not working.
    static let quiet: Duration = .seconds(120)

    private let assertions: any PowerAssertions
    private var held: UInt32?

    init(_ assertions: any PowerAssertions) {
        self.assertions = assertions
    }

    /// Takes the assertion when it is wanted and not held, and lets go when it is held and
    /// not wanted. When macOS refuses it, the next call tries again.
    mutating func hold(_ wanted: Bool) {
        if wanted, held == nil {
            held = assertions.create(reason: KeepAwake.reason)
        } else if !wanted, let id = held {
            assertions.release(id)
            held = nil
        }
    }
}

/// While no host is attached, the app's own `KeepAwake` cannot see that an agent works. The
/// broker then keeps the Mac awake itself, when the user has that setting on: for as long as
/// the agent has written something in the last two minutes.
extension AgentBroker {
    /// The agent wrote a line.
    func noteOutput() {
        lastOutput = clock.now()
        refreshPower()
    }

    /// Holds or releases the assertion for the state the broker is in now. While it is held,
    /// one task waits for the moment the agent will have been quiet for long enough.
    func refreshPower() {
        let quietAt = lastOutput.map { $0 + BrokerPower.quiet }
        let wanted = arguments.keepAwake && host == nil && result == nil && quietAt.map { clock.now() < $0 } == true
        power.hold(wanted)
        guard wanted, powerTimer == nil, let quietAt else { return }
        powerTimer = Task { [clock] in
            try? await clock.sleep(quietAt - clock.now())
            self.powerTimerFired()
        }
    }

    private func powerTimerFired() {
        powerTimer = nil
        refreshPower()
    }
}
