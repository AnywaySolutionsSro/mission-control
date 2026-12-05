import Foundation
import MCProtocol

/// Runs one connection's requests in order, one at a time, off the read loop. The read
/// loop only hands a request over, so it keeps reading (pings above all) while a slow
/// request is answered.
///
/// The lane is bounded by count and by the bytes of the queued lines, and `submit` never
/// waits: the read loop must never wait for a lane, because the client's acknowledgements
/// arrive on it and the lane's own replies may need them to leave. A request that finds
/// the lane full is refused (`ControlServer` answers it with an error and the link stays).
///
/// A read that only asks for the current state replaces an older one for the same thing
/// that is still queued (`ClientMessage.coalescingKey`): the client wants the newest answer,
/// and switching sessions quickly then costs one request, not one per switch.
actor RequestLane {
    typealias Handler = @Sendable (ClientMessage) async -> Void

    /// What became of a submitted request.
    enum Outcome: Sendable, Equatable {
        case queued
        /// It took the place of an older request for the same thing.
        case replaced
        /// The lane is full: the request was not taken.
        case full
    }

    struct Limits: Sendable, Equatable {
        /// Far more than a client has outstanding in normal use: reconnecting with 40
        /// projects asks for about 50 things at once.
        var requests = 256
        /// The queued lines together. An attachment chunk alone is about 700 KB.
        var bytes = 4 * 1024 * 1024
    }

    private struct Queued {
        var message: ClientMessage
        var bytes: Int
        let key: String?
    }

    private let limits: Limits
    private let handle: Handler
    private var queue: [Queued] = []
    private var queuedBytes = 0
    private var running = false
    private var closed = false
    private var waitingForEnd: [CheckedContinuation<Void, Never>] = []

    init(limits: Limits = Limits(), handle: @escaping Handler) {
        self.limits = limits
        self.handle = handle
    }

    /// Requests waiting their turn.
    var queued: Int { queue.count }

    /// Queues `message`, whose line was `bytes` long, and returns at once. A request
    /// submitted after `shutdown()` is dropped (`.queued`: there is nothing to refuse).
    func submit(_ message: ClientMessage, bytes: Int = 0) -> Outcome {
        guard !closed else { return .queued }
        let key = message.coalescingKey
        if let key, let index = queue.firstIndex(where: { $0.key == key }) {
            queuedBytes += bytes - queue[index].bytes
            queue[index].message = message
            queue[index].bytes = bytes
            return .replaced
        }
        // An empty lane takes any request, so one large line is never refused for its size.
        guard queue.isEmpty || (queue.count < limits.requests && queuedBytes + bytes <= limits.bytes) else { return .full }
        queue.append(Queued(message: message, bytes: bytes, key: key))
        queuedBytes += bytes
        guard !running else { return .queued }
        running = true
        Task { await self.drain() }
        return .queued
    }

    private func drain() async {
        while !closed, !queue.isEmpty {
            let next = queue.removeFirst()
            queuedBytes -= next.bytes
            await handle(next.message)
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
        queuedBytes = 0
        guard running else { return }
        await withCheckedContinuation { waitingForEnd.append($0) }
    }
}

/// A connection's four lanes, each serial and in order. Requests that can take long or
/// answer with a large chunk (git, review, artifacts, attachments, scans) go through `slow`.
/// Deciding (`decide`, `answerQuestion`) has `decisions` and watching a conversation
/// (`watchTimeline`, `unwatchTimeline`) has `watches`, so neither waits behind a request of
/// `interactive` that starts a cold agent (`sendText`, `startSession`, `resumeSession`,
/// `restartSession` and the rest). Messages that depend on each other's order share a lane:
/// a session's input, its cancel and its interrupt; a watch and its unwatch; a verdict and a
/// second verdict.
///
/// The lanes differ in how they answer. A slow request's replies may wait for the client to
/// take what is ahead of them. Every other lane's replies never wait (`ClientWriter.push`),
/// so deciding or interrupting is never held up by output.
struct RequestLanes: Sendable {
    /// Handles one request and sends its replies through the given way.
    typealias Handler = @Sendable (ClientMessage, _ isInteractive: Bool) async -> Void

    /// Where a request goes (`ClientMessage.requestLane`).
    enum Kind: Sendable, Equatable {
        case interactive, decisions, watches, slow
    }

    let interactive: RequestLane
    let decisions: RequestLane
    let watches: RequestLane
    let slow: RequestLane

    init(limits: RequestLane.Limits = RequestLane.Limits(), handle: @escaping Handler) {
        interactive = RequestLane(limits: limits) { await handle($0, true) }
        decisions = RequestLane(limits: limits) { await handle($0, true) }
        watches = RequestLane(limits: limits) { await handle($0, true) }
        slow = RequestLane(limits: limits) { await handle($0, false) }
    }

    /// Hands `message` (a line of `bytes`) to its lane.
    func submit(_ message: ClientMessage, bytes: Int = 0) async -> RequestLane.Outcome {
        await lane(message.requestLane).submit(message, bytes: bytes)
    }

    func lane(_ kind: Kind) -> RequestLane {
        switch kind {
        case .interactive: interactive
        case .decisions: decisions
        case .watches: watches
        case .slow: slow
        }
    }

    func shutdown() async {
        for lane in [interactive, decisions, watches, slow] { await lane.shutdown() }
    }
}

extension ClientMessage {
    /// The lane this request is answered on (`RequestLanes`).
    var requestLane: RequestLanes.Kind {
        switch self {
        case .decide, .answerQuestion: .decisions
        case .watchTimeline, .unwatchTimeline: .watches
        default: isSlowRequest ? .slow : .interactive
        }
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
             .scanLeftovers, .cleanUpLeftovers, .restoreCleanup, .purgeCleanup, .endLingeringSessions, .retryLingeringCheck, .skipLingeringCheck,
             .fetchProjectLogo, .findProjectLogos, .setProjectLogo,
             .listProjects, .listConversations,
             .listProjectSources, .previewProjectSource, .browseDirectory, .addProjectSource, .removeProjectSource:
            true
        default:
            false
        }
    }
}

extension ClientMessage {
    /// For a read that only asks for the current state: what it asks about. A newer request
    /// with the same key replaces a queued older one (`RequestLane`). Nil for everything
    /// else: a request that changes something is never dropped or reordered.
    var coalescingKey: String? {
        switch self {
        case .gitStatus(let target): "gitStatus \(target)"
        case .fileDiff(let sessionId, let path, let base): "fileDiff \(sessionId) \(base) \(path)"
        case .listChanges(let sessionId, let base): "listChanges \(sessionId) \(base)"
        case .listArtifacts(let sessionId): "listArtifacts \(sessionId)"
        default: nil
        }
    }
}
