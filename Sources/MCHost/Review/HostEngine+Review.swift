import Foundation
import MCProtocol

/// Serving the review: a session's change list, one file's diff, and file text. Answers go
/// to the requesting client only, and each fits `ReviewLimits.maxAnswerBytes` encoded.
///
/// No file is read on the engine's actor: a read that hangs (a link onto a dead network
/// volume) must never keep the host from answering an approval. File text is read on
/// `reviewReads`, with a deadline.
extension HostEngine {
    static let readTimedOut = "the host could not read the file in time"

    /// Where a session's changes live: its worktree when it has one, else the project.
    func reviewRoot(of session: SessionInfo) -> URL {
        URL(fileURLWithPath: checkoutRoot(of: session).path, isDirectory: true)
    }

    var reviewStarts: ReviewStartStore {
        ReviewStartStore(directory: paths.root.appendingPathComponent("review", isDirectory: true))
    }

    /// Records HEAD for "changes since the session started". Best effort.
    func recordReviewStart(of session: SessionInfo) async {
        guard let head = await review.head(root: reviewRoot(of: session)) else { return }
        if !reviewStarts.record(head, for: session.id) {
            log("host: could not record the start commit of session \(session.id)")
        }
    }

    func handleReview(_ message: ClientMessage) async -> [ServerMessage] {
        switch message {
        case .listChanges(let sessionId, let base):
            return await reviewing(sessionId) { session in
                [await self.changeList(session, base: base)]
            }
        case .fileDiff(let sessionId, let path, let base):
            return await reviewing(sessionId) { session in
                [await self.fileDiff(session, path: path, base: base)]
            }
        case .readFile(let sessionId, let path, let startLine):
            return await reviewing(sessionId) { session in
                [await self.fileChunk(session, path: path, startLine: startLine)]
            }
        default:
            return []
        }
    }

    private func reviewing(_ sessionId: String, _ body: (SessionInfo) async -> [ServerMessage]) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let found else { return [.error(HostErrorText.unknownSession)] }
        return await body(found)
    }

    private func changeList(_ session: SessionInfo, base: ReviewBase) async -> ServerMessage {
        do {
            let listing = try await review.changes(
                root: reviewRoot(of: session), base: base, startCommit: reviewStarts.commit(for: session.id))
            let short = listing.baseCommit == ChangeReview.emptyTree ? "empty" : String(listing.baseCommit.prefix(12))
            return Self.fitted(listing.files) { files in
                .changes(ChangeList(sessionId: session.id, base: base, baseCommit: short, files: files, totalFiles: listing.totalFiles))
            }
        } catch {
            return .changes(ChangeList(sessionId: session.id, base: base, baseCommit: nil, files: [], totalFiles: 0, error: error.message))
        }
    }

    private func fileDiff(_ session: SessionInfo, path: String, base: ReviewBase) async -> ServerMessage {
        do {
            let diff = try await review.fileDiff(
                sessionId: session.id, root: reviewRoot(of: session), path: path, base: base,
                startCommit: reviewStarts.commit(for: session.id), reader: ReviewFileReader(home: projectHome))
            let message = ServerMessage.fileDiff(diff)
            guard Self.fits(message) else {
                return .fileDiff(FileDiff(sessionId: session.id, path: path, base: base, hunks: [], tooLarge: true))
            }
            return message
        } catch {
            return .fileDiff(FileDiff(sessionId: session.id, path: path, base: base, hunks: [], refusal: error.message))
        }
    }

    private func fileChunk(_ session: SessionInfo, path: String, startLine: Int) async -> ServerMessage {
        let (id, root, home) = (session.id, reviewRoot(of: session), projectHome)
        // `chunkBytes` of sanitized text at most doubles when JSON-escaped, so a chunk fits.
        let chunk = await reviewReads.run {
            ReviewFileReader(home: home).chunk(sessionId: id, root: root, path: path, startLine: startLine)
        }
        return .fileChunk(chunk ?? FileChunk(
            sessionId: id, path: path, startLine: max(startLine, 1), lines: [], totalLines: 0, byteSize: 0,
            refusal: Self.readTimedOut))
    }

    /// Replaces the queue file text is read on (tests: a short deadline).
    func setReviewReads(_ reads: BlockingReads) {
        reviewReads = reads
    }

    /// Whether `message` encodes within `ReviewLimits.maxAnswerBytes`.
    static func fits(_ message: ServerMessage) -> Bool {
        ((try? LineCodec.encode(message))?.count ?? Int.max) <= ReviewLimits.maxAnswerBytes
    }

    /// The message for the longest prefix of `items` (halving) that fits.
    static func fitted<T>(_ items: [T], _ make: ([T]) -> ServerMessage) -> ServerMessage {
        var count = items.count
        while count > 0, !fits(make(Array(items.prefix(count)))) {
            count /= 2
        }
        return make(Array(items.prefix(count)))
    }
}
