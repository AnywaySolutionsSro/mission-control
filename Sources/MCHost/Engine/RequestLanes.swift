import Foundation
import MCProtocol

/// Runs one connection's requests in order, one at a time, off the read loop. The read
/// loop only hands a request over, so it keeps reading (pings above all) while a slow
/// request is answered.
///
/// The lane is bounded and `submit` never waits: with `capacity` requests queued it refuses,
/// and the connection ends (`ControlServer`). The read loop must never wait for a lane: the
/// client's acknowledgements arrive on it, and without them the lane's own replies could
/// never leave.
actor RequestLane {
    typealias Handler = @Sendable (ClientMessage) async -> Void

    /// More than a client has outstanding in any normal use (uploads and downloads go one
    /// chunk at a time), and a bound on what a hostile one can make the host hold.
    static let defaultCapacity = 32

    private let capacity: Int
    private let handle: Handler
    private var queue: [ClientMessage] = []
    private var running = false
    private var closed = false
    private var waitingForEnd: [CheckedContinuation<Void, Never>] = []

    init(capacity: Int = RequestLane.defaultCapacity, handle: @escaping Handler) {
        self.capacity = max(capacity, 1)
        self.handle = handle
    }

    /// Requests waiting their turn.
    var queued: Int { queue.count }

    /// Queues `message` and returns at once. False when the lane is full; a request
    /// submitted after `shutdown()` is dropped (true: there is nothing to refuse).
    func submit(_ message: ClientMessage) -> Bool {
        guard !closed else { return true }
        guard queue.count < capacity else { return false }
        queue.append(message)
        guard !running else { return true }
        running = true
        Task { await self.drain() }
        return true
    }

    private func drain() async {
        while !closed, !queue.isEmpty {
            let message = queue.removeFirst()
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
        guard running else { return }
        await withCheckedContinuation { waitingForEnd.append($0) }
    }
}

/// A connection's two lanes. Requests that can take long or answer with a large chunk
/// (git, review, artifacts, attachments, scans) go through `slow`; everything a person is
/// waiting on (deciding, interrupting, sending, watching) goes through `interactive` and
/// never queues behind them. Each lane keeps its order, and messages that depend on each
/// other's order share a lane.
///
/// The two differ in how they answer. A slow request's replies may wait for the client to
/// take what is ahead of them. An interactive request's replies never wait
/// (`ClientWriter.push`), so deciding or interrupting is never held up by output.
struct RequestLanes: Sendable {
    /// Handles one request and sends its replies through the given way.
    typealias Handler = @Sendable (ClientMessage, _ isInteractive: Bool) async -> Void

    let interactive: RequestLane
    let slow: RequestLane

    init(capacity: Int = RequestLane.defaultCapacity, handle: @escaping Handler) {
        interactive = RequestLane(capacity: capacity) { await handle($0, true) }
        slow = RequestLane(capacity: capacity) { await handle($0, false) }
    }

    /// False when the request's lane is full.
    func submit(_ message: ClientMessage) async -> Bool {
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
