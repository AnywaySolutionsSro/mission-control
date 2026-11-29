import Foundation
import MCProtocol

/// Sessions that went (W4-FIX): ending one keeps its conversation open, read-only, and its
/// views kept refreshing (the artifact chips' listing, the Git chip, ports, review), so the
/// host answered "unknown session" and the user saw it as an error toast. Once this client
/// knows a session is gone it asks nothing more about it, and an "unknown session" answer
/// to a request sent just before it went is not shown.
extension AppModel {
    static let unknownSession = "unknown session"
    /// Sessions remembered as gone, and per-session requests remembered for matching answers.
    static let goneLimit = 256
    static let sessionRequestLimit = 64

    /// The session a request asks about, when it fails for a session the host forgot.
    /// Stopping requests (`unwatchPorts`, `unwatchTimeline`) and `retire` always go, and so
    /// does the preview of a kept worktree's removal: its session has ended by definition.
    static func scope(of message: ClientMessage) -> String? {
        switch message {
        case .listArtifacts(let id), .pinArtifact(let id, _), .unpinArtifact(let id, _),
             .readArtifactChunk(let id, _, _, _), .prepareArtifactDownload(let id, _), .watchPorts(let id),
             .listChanges(let id, _), .fileDiff(let id, _, _), .readFile(let id, _, _):
            id
        case .previewGitAction(.session(let id), let action) where action != .removeWorktree:
            id
        case .gitStatus(.session(let id)), .renameSession(let id, _):
            id
        default:
            nil
        }
    }

    func isGone(_ sessionId: String) -> Bool {
        goneSessions.contains(sessionId)
    }

    /// Sends a request of a per-session panel unless its session is gone.
    func sendScoped(_ message: ClientMessage) {
        if let id = Self.scope(of: message) {
            guard !isGone(id) else { return }
            sessionRequests = Array((sessionRequests + [id]).suffix(Self.sessionRequestLimit))
        }
        onSend(message)
    }

    func noteGone(_ ids: some Sequence<String>) {
        let added = ids.filter { !isGone($0) }
        guard !added.isEmpty else { return }
        goneSessions = Array((goneSessions + added).suffix(Self.goneLimit))
    }

    /// A session the host (still, or again) reports is not gone.
    func noteBack(_ id: String) {
        goneSessions.removeAll { $0 == id }
    }

    /// The names of the requests `scope(of:)` covers: a per-session panel's.
    static let scopedRequests: Set<String> = [
        "listArtifacts", "pinArtifact", "unpinArtifact", "readArtifactChunk", "prepareArtifactDownload", "watchPorts",
        "listChanges", "fileDiff", "readFile", "gitStatus", "previewGitAction", "renameSession",
    ]

    /// True when a structured error answering a per-session panel's request says its session,
    /// which went since, is unknown: not shown.
    func isQuiet(_ error: HostError) -> Bool {
        guard error.code == .unknownSession, let subject = error.subject, let id = subject.sessionId, isGone(id),
              subject.request.map(Self.scopedRequests.contains) == true
        else { return false }
        if let index = sessionRequests.firstIndex(of: id) {
            sessionRequests.remove(at: index)
        }
        return true
    }

    /// True when `text` answers a request about a session that went since: not shown.
    /// Each such answer matches one request.
    func isQuietError(_ text: String) -> Bool {
        guard text == Self.unknownSession, let index = sessionRequests.firstIndex(where: isGone) else { return false }
        sessionRequests.remove(at: index)
        return true
    }
}
