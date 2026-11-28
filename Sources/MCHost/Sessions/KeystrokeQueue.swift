import Foundation

/// Runs keystroke jobs one at a time per session, in the order they were submitted, so a
/// send and an interrupt (or two sends, or a dialog answer) never interleave in one pane.
/// Jobs for different sessions run independently. A job runs to the end even when its
/// caller is cancelled: half a message in the pane is worse than a late one.
public actor KeystrokeQueue {
    private var tails: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Jobs submitted so far (for tests).
    private(set) var submitted = 0

    public init() {}

    public func run<T: Sendable>(
        _ key: String, _ job: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        submitted += 1
        let previous = tails[key]?.task
        let work = Task<T, any Error> {
            await previous?.value
            return try await job()
        }
        let token = UUID()
        tails[key] = (token, Task { _ = try? await work.value })
        defer {
            if tails[key]?.token == token { tails[key] = nil }
        }
        return try await work.value
    }

    /// Sessions with a job queued or running (for tests).
    var busyKeys: Int { tails.count }
}
