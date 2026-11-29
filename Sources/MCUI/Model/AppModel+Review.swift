import Foundation
import MCProtocol

/// The Review sheet: opening it for a session, routing the host's answers to it, the
/// "Review changes (N)" count, and sending "Ask the session to…".
extension AppModel {
    static let reviewNeedsGit = "Review needs a git repository: this project folder has none."

    /// Whether the project at `path` is a git repository, as far as this client knows (W4-ROOTS):
    /// only a project the host lists without git is not.
    public func isGitProject(_ path: String) -> Bool {
        projects.first { $0.path == path }?.isGitRepository ?? true
    }

    /// Opens the review of a known session (changes against HEAD).
    public func openReview(sessionId: String) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
        guard isGitProject(session.projectPath) else {
            showToast(.info, Self.reviewNeedsGit)
            return
        }
        let name = SessionRowModel(session).name
        review = ReviewModel(sessionId: sessionId, sessionName: name) { [weak self] message in
            self?.sendScoped(message)
        }
    }

    public func closeReview() {
        review = nil
    }

    /// Asks the host how many files the session changed, for the review button.
    public func refreshChangeCount(sessionId: String) {
        guard sessions.contains(where: { $0.id == sessionId }) else { return }
        sendScoped(.listChanges(sessionId: sessionId, base: .head))
    }

    /// The review button's title: "Review changes (3)", or without a count before one is known.
    public func reviewButtonTitle(sessionId: String) -> String {
        changeCounts[sessionId].map { "Review changes (\($0))" } ?? "Review changes"
    }

    /// Sends the ask bar's text to the session and closes the review.
    public func sendReviewAsk() {
        guard let review, let text = review.askDraft?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return
        }
        // Refused (a full offline queue): the ask bar keeps the text.
        guard sendText(sessionId: review.sessionId, text: text) else { return }
        showToast(.info, "Sent to " + review.sessionName)
        closeReview()
    }

    func applyReview(_ message: ServerMessage) {
        switch message {
        case .changes(let list):
            if list.base == .head, list.error == nil {
                changeCounts[list.sessionId] = list.totalFiles
            }
            review?.apply(list)
        case .fileDiff(let diff):
            review?.apply(diff)
        case .fileChunk(let chunk):
            review?.apply(chunk)
        default:
            return
        }
    }
}
