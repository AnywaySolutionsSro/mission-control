import Foundation
import MCProtocol

/// Samples the Studio's health every `interval` while at least one client watches, and
/// sends each sample to every watcher. Nothing runs while nobody watches.
public actor HealthMonitor {
    public static let defaultInterval: Duration = .seconds(10)
    /// A watcher that falls this far behind only gets the newest samples.
    static let watcherBuffer = 2

    private let sample: @Sendable () async -> StudioHealth
    private let interval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var watchers: [UUID: AsyncStream<StudioHealth>.Continuation] = [:]
    private var loop: Task<Void, Never>?
    private(set) var latest: StudioHealth?

    public init(
        interval: Duration = HealthMonitor.defaultInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sample: @escaping @Sendable () async -> StudioHealth
    ) {
        self.interval = interval
        self.sleep = sleep
        self.sample = sample
    }

    public init(sampler: HealthSampler, interval: Duration = HealthMonitor.defaultInterval) {
        self.init(interval: interval) { await sampler.sample() }
    }

    /// Samples now (a newcomer sees the latest sample at once), then every `interval`.
    /// Cancelling the iteration, or dropping the stream, stops watching.
    public func watch() -> AsyncStream<StudioHealth> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: StudioHealth.self, bufferingPolicy: .bufferingNewest(Self.watcherBuffer))
        let id = UUID()
        watchers[id] = continuation
        continuation.onTermination = { _ in
            Task { await self.unwatch(id) }
        }
        if let latest {
            continuation.yield(latest)
        }
        if loop == nil {
            loop = Task { await self.run() }
        }
        return stream
    }

    var watcherCount: Int { watchers.count }
    var isSampling: Bool { loop != nil }

    private func unwatch(_ id: UUID) {
        watchers[id] = nil
        if watchers.isEmpty {
            loop?.cancel()
            loop = nil
            latest = nil
        }
    }

    private func run() async {
        repeat {
            publish(await sample())
        } while (try? await sleep(interval)) != nil && !Task.isCancelled
    }

    private func publish(_ health: StudioHealth) {
        latest = health
        for continuation in watchers.values {
            continuation.yield(health)
        }
    }
}
