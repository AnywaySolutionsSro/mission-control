import Foundation
import MCProtocol

/// Runs one connection's requests in order, one at a time, off the read loop. The read
/// loop only hands a request over, so it keeps reading (pings above all) while a slow
/// request is answered.
///
/// The lane is bounded: `submit` waits while `capacity` requests are queued, which pushes
/// back on a client that asks faster than it is answered.
actor RequestLane {
    typealias Handler = @Sendable (ClientMessage) async -> Void

    /// Small: a queued request holds its whole line (up to 1 MiB), and a client rarely has
    /// more than a few outstanding. A full lane only makes the read loop wait.
    static let defaultCapacity = 8

    private let capacity: Int
    private let handle: Handler
    private var queue: [ClientMessage] = []
    private var running = false
    private var closed = false
    private var waitingForRoom: [CheckedContinuation<Void, Never>] = []
    private var waitingForEnd: [CheckedContinuation<Void, Never>] = []

    init(capacity: Int = RequestLane.defaultCapacity, handle: @escaping Handler) {
        self.capacity = max(capacity, 1)
        self.handle = handle
    }

    /// Requests waiting their turn.
    var queued: Int { queue.count }

    /// Queues `message`. A request submitted after `shutdown()` is dropped.
    func submit(_ message: ClientMessage) async {
        while !closed, queue.count >= capacity {
            await withCheckedContinuation { waitingForRoom.append($0) }
        }
        guard !closed else { return }
        queue.append(message)
        guard !running else { return }
        running = true
        Task { await self.drain() }
    }

    private func drain() async {
        while !closed, !queue.isEmpty {
            let message = queue.removeFirst()
            waitingForRoom.forEach { $0.resume() }
            waitingForRoom = []
            await handle(message)
        }
        running = false
        waitingForEnd.forEach { $0.resume() }
        waitingForEnd = []
    }

    /// Handles `message` now, beside the lane's order (a request that may take minutes).
    nonisolated func handleNow(_ message: ClientMessage) async {
        await handle(message)
    }

    /// Drops what is queued and returns once the request being handled is done, so nothing
    /// of this connection runs after its cleanup.
    func shutdown() async {
        closed = true
        queue = []
        waitingForRoom.forEach { $0.resume() }
        waitingForRoom = []
        guard running else { return }
        await withCheckedContinuation { waitingForEnd.append($0) }
    }
}

/// A connection's two lanes. Requests that can take long or answer with a large chunk
/// (git, review, artifacts, attachments, scans) go through `slow`; everything a person is
/// waiting on (deciding, interrupting, sending, watching) goes through `interactive` and
/// never queues behind them. Each lane keeps its order, and messages that depend on each
/// other's order share a lane.
struct RequestLanes: Sendable {
    let interactive: RequestLane
    let slow: RequestLane

    init(capacity: Int = RequestLane.defaultCapacity, handle: @escaping RequestLane.Handler) {
        interactive = RequestLane(capacity: capacity, handle: handle)
        slow = RequestLane(capacity: capacity, handle: handle)
    }

    func submit(_ message: ClientMessage) async {
        await (message.isSlowRequest ? slow : interactive).submit(message)
    }

    func shutdown() async {
        await interactive.shutdown()
        await slow.shutdown()
    }
}

extension ClientMessage {
    /// True for requests answered on the slow lane (`RequestLanes`).
    var isSlowRequest: Bool {
        switch self {
        case .gitStatus, .previewGitAction, .confirmGitAction,
             .listChanges, .fileDiff, .readFile,
             .listArtifacts, .pinArtifact, .unpinArtifact, .readArtifactChunk, .readDownloadChunk, .releaseArtifactDownload,
             .beginAttachment, .attachmentChunk, .endAttachment, .cancelAttachment,
             .scanLeftovers, .cleanUpLeftovers,
             .fetchProjectLogo, .findProjectLogos, .setProjectLogo,
             .listProjects, .listConversations,
             .listProjectSources, .previewProjectSource, .browseDirectory, .addProjectSource, .removeProjectSource:
            true
        default:
            false
        }
    }
}
