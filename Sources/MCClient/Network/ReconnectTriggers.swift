import AppKit
import Foundation
import Network

/// Why the link may have died unnoticed, so the client checks it now instead of waiting
/// for the heartbeat or the backoff.
public enum ReconnectTrigger: Sendable, Equatable {
    /// The Mac woke from sleep.
    case wake
    /// The network became usable, or moved to other interfaces or another gateway (Wi-Fi to
    /// a hotspot, one Wi-Fi network to another).
    case networkChanged
    /// The app came back to the front after a long time away.
    case becameActive
}

/// A network path, reduced to what decides whether to reconnect.
public struct NetworkPath: Sendable, Equatable {
    public let isSatisfied: Bool
    public let interfaces: [String]
    /// The routers in use. Two Wi-Fi networks share an interface name, not a gateway.
    public let gateways: [String]

    public init(isSatisfied: Bool, interfaces: [String], gateways: [String] = []) {
        self.isSatisfied = isSatisfied
        self.interfaces = interfaces
        self.gateways = gateways
    }
}

public enum AppActivity: Sendable, Equatable {
    case resigned, became
}

/// Where the triggers come from; tests feed their own streams.
public struct ReconnectTriggerSources: Sendable {
    public var wakes: @Sendable () -> AsyncStream<Void>
    public var paths: @Sendable () -> AsyncStream<NetworkPath>
    public var activity: @Sendable () -> AsyncStream<AppActivity>

    public init(
        wakes: @escaping @Sendable () -> AsyncStream<Void>,
        paths: @escaping @Sendable () -> AsyncStream<NetworkPath>,
        activity: @escaping @Sendable () -> AsyncStream<AppActivity>
    ) {
        self.wakes = wakes
        self.paths = paths
        self.activity = activity
    }

    /// The Mac's wake notifications, `NWPathMonitor`, and the app's activation.
    public static func live(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        appCenter: NotificationCenter = .default
    ) -> ReconnectTriggerSources {
        ReconnectTriggerSources(
            wakes: { notifications(workspaceCenter, [NSWorkspace.didWakeNotification: ()]) },
            paths: pathUpdates,
            activity: {
                notifications(appCenter, [
                    NSApplication.didResignActiveNotification: AppActivity.resigned,
                    NSApplication.didBecomeActiveNotification: .became,
                ])
            }
        )
    }

    /// For each notification posted to `center` while the stream is read, the value its
    /// name maps to.
    static func notifications<Value: Sendable>(
        _ center: NotificationCenter,
        _ values: [Notification.Name: Value]
    ) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream()
        let observers = values.map { name, value in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield(value) }
        }
        let token = ObserverToken(center: center, observers: observers)
        continuation.onTermination = { _ in token.remove() }
        return stream
    }

    /// Every path `NWPathMonitor` reports, the current one first.
    static func pathUpdates() -> AsyncStream<NetworkPath> {
        let (stream, continuation) = AsyncStream<NetworkPath>.makeStream()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            continuation.yield(NetworkPath(
                isSatisfied: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name),
                gateways: path.gateways.map(String.init(describing:))))
        }
        continuation.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "octopod.path-monitor"))
        return stream
    }
}

/// Observers to remove when a notification stream ends. NotificationCenter's add and remove
/// are thread-safe.
private final class ObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let observers: [any NSObjectProtocol]

    init(center: NotificationCenter, observers: [any NSObjectProtocol]) {
        self.center = center
        self.observers = observers
    }

    func remove() {
        observers.forEach(center.removeObserver)
    }
}

/// Turns path updates into "the network changed" moments: the path became usable, or a
/// usable path moved to other interfaces or another gateway. The first update is only the
/// starting point. A false alarm costs one ping (`HostConnection.checkNow`).
struct PathChangeDetector {
    private var last: NetworkPath?

    mutating func update(_ path: NetworkPath) -> Bool {
        defer { last = path }
        guard let last, path.isSatisfied else { return false }
        return !last.isSatisfied || last.interfaces != path.interfaces || last.gateways != path.gateways
    }
}

/// Turns activation into "back after a long time": the app resigned at least `threshold`
/// before it became active again.
struct ActivityTracker {
    let threshold: Duration
    private var resignedAt: ContinuousClock.Instant?

    init(threshold: Duration) {
        self.threshold = threshold
    }

    mutating func update(_ activity: AppActivity, at time: ContinuousClock.Instant) -> Bool {
        switch activity {
        case .resigned:
            resignedAt = time
            return false
        case .became:
            defer { resignedAt = nil }
            return resignedAt.map { time - $0 >= threshold } ?? false
        }
    }
}

public enum ReconnectTriggers {
    /// How long the app must have been in the background before activating it checks the link.
    public static let inactivityThreshold: Duration = .seconds(60)

    /// One stream of every trigger from `sources`, until it is no longer read.
    public static func events(
        from sources: ReconnectTriggerSources,
        inactivityThreshold: Duration = inactivityThreshold,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) -> AsyncStream<ReconnectTrigger> {
        let (stream, continuation) = AsyncStream<ReconnectTrigger>.makeStream()
        let task = Task {
            await withDiscardingTaskGroup { group in
                group.addTask {
                    for await _ in sources.wakes() {
                        continuation.yield(.wake)
                    }
                }
                group.addTask {
                    var detector = PathChangeDetector()
                    for await path in sources.paths() where detector.update(path) {
                        continuation.yield(.networkChanged)
                    }
                }
                group.addTask {
                    var tracker = ActivityTracker(threshold: inactivityThreshold)
                    for await activity in sources.activity() where tracker.update(activity, at: now()) {
                        continuation.yield(.becameActive)
                    }
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
