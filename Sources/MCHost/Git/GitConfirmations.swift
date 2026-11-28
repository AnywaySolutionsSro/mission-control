import Foundation
import MCProtocol

/// A writing git action the host previewed and will run once confirmed.
struct PendingGitAction: Equatable, Sendable {
    let action: GitAction
    let target: GitTarget
    let directory: String
    /// The branch the checkout was on at preview time; the action is refused if it moved.
    let branch: String?
    /// What runs, with the tool's name first (as previewed).
    let command: [String]
    let expiresAt: Date
    /// HEAD at preview time (a full hash): the action is refused if a commit was added since.
    var head: String?
    /// Where it publishes, as resolved at preview time: the push URL, or the GitHub
    /// repository of a pull request. The action is refused if it resolves differently later.
    var destination: String?
    /// `destination` as the preview showed it.
    var shownDestination: String?
}

/// Single-use confirmation tokens: random, short-lived, and spent on the first attempt
/// whether or not it is still valid. At most `maxPending` are outstanding (the oldest go).
struct GitConfirmations: Sendable {
    static let lifetime: TimeInterval = 120
    static let maxPending = 32

    private var pending: [UUID: PendingGitAction] = [:]
    private var order: [UUID] = []

    var count: Int { pending.count }

    mutating func issue(_ action: PendingGitAction, token: UUID = UUID()) -> UUID {
        pending[token] = action
        order.append(token)
        while order.count > Self.maxPending {
            pending[order.removeFirst()] = nil
        }
        return token
    }

    /// The action for `token` if it was issued, not used yet and not expired at `now`.
    mutating func redeem(_ token: UUID, now: Date) -> PendingGitAction? {
        order.removeAll { $0 == token }
        guard let action = pending.removeValue(forKey: token), now < action.expiresAt else { return nil }
        return action
    }
}
