import Foundation
import MCProtocol

/// What the supervisor's follow tools ask the engine (`session_checks`, `ship_readiness`,
/// `attention`). Reads only, of what the engine already holds: the store, the timeline it was
/// fed (`TimelineService.heldItems`), the review-opened record and git without GitHub. No
/// check runs here, no `gh` starts, no agent is called.
extension HostEngine {
    /// The session's tool calls from its held timeline (the newest `FollowTools.maxScanned`)
    /// and when its review was last opened; nil for a session the store does not hold.
    public func supervisorSessionWork(sessionId: String) async -> SupervisorSessionWork? {
        guard ((try? session(sessionId)) ?? nil) != nil else { return nil }
        let items = await timeline?.heldItems(sessionId) ?? []
        let calls = items.filter { if case .toolCall = $0.kind { true } else { false } }.suffix(FollowTools.maxScanned)
        return SupervisorSessionWork(calls: Array(calls), reviewOpenedAt: reviewOpenings.date(for: sessionId))
    }

    /// The git state of the session's checkout (its worktree, or its project), read without
    /// GitHub: no `gh` runs. Nil for a session the host does not know.
    public func supervisorSessionGit(sessionId: String) async -> GitInfo? {
        let target = GitTarget.session(id: sessionId)
        guard case .success(let place) = gitPlace(target) else { return nil }
        return await git.info(
            target: target, directory: place.directory, worktreePath: place.worktree?.path, keptFor: nil, readsGitHub: false)
    }

    /// The engine's clock, and for each working session (at most `SessionReadTools.maxListed`)
    /// when its turn began and when it last showed something new (`workingSpan`). A store that
    /// cannot be read has no working sessions and no pending decisions it can vouch for (nil).
    public func supervisorAttentionFacts() async -> SupervisorAttentionFacts {
        let working = ((try? store.sessions()) ?? []).filter { $0.status == .working }.prefix(SessionReadTools.maxListed)
        var spans: [String: SupervisorWorkingSpan] = [:]
        for session in working {
            spans[session.id] = Self.workingSpan(session, items: await timeline?.heldItems(session.id) ?? [])
        }
        let pending = (try? store.pendingDecisions()).map { Set($0.map(\.id)) }
        return SupervisorAttentionFacts(now: clock(), working: spans, pendingDecisions: pending)
    }

    /// The turn began at the latest user message the timeline holds (else its first item,
    /// else the session's last activity); it last showed something at its newest item or its
    /// last activity, whichever is later.
    static func workingSpan(_ session: SessionInfo, items: [TimelineItem]) -> SupervisorWorkingSpan {
        let turn = items.last { if case .userMessage = $0.kind { true } else { false } }?.at ?? items.first?.at
        let last = max(items.map(\.at).max() ?? session.lastActivity, session.lastActivity)
        return SupervisorWorkingSpan(since: min(turn ?? session.lastActivity, last), lastItem: last)
    }

    // MARK: - Review opened

    nonisolated var reviewOpenings: ReviewOpenedStore {
        ReviewOpenedStore(directory: paths.root.appendingPathComponent("review-opened", isDirectory: true))
    }

    /// Records that a client opened the review of a session the store holds. Best effort.
    /// Called once a diff was served to a client.
    func noteReviewOpened(_ sessionId: String) {
        guard ((try? session(sessionId)) ?? nil) != nil else { return }
        if !reviewOpenings.record(clock(), for: sessionId) {
            log("host: could not record that the review of session \(sessionId) was opened")
        }
    }
}

/// When a client last opened each session's review: one small file per session, named by its
/// id (`ReviewStartStore.url(for:)` rules), holding milliseconds since 1970.
struct ReviewOpenedStore: Sendable {
    let directory: URL
    /// Bytes of a recorded value at most.
    static let maxBytes = 24

    /// Records `date` for the session. False when the id, the date or the directory is refused.
    @discardableResult
    func record(_ date: Date, for sessionId: String) -> Bool {
        guard let url = ReviewStartStore(directory: directory).url(for: sessionId),
              let ms = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()),
              (try? HostPaths.secureDirectory(directory.path(percentEncoded: false))) != nil,
              (try? Data(String(ms).utf8).write(to: url, options: [.atomic])) != nil else { return false }
        return true
    }

    /// Forgets the session's record.
    func remove(_ sessionId: String) {
        guard let url = ReviewStartStore(directory: directory).url(for: sessionId) else { return }
        unlink(url.path(percentEncoded: false))
    }

    /// The recorded date, if a valid one is recorded.
    func date(for sessionId: String) -> Date? {
        guard let url = ReviewStartStore(directory: directory).url(for: sessionId),
              let data = try? Data(contentsOf: url), data.count <= Self.maxBytes,
              let ms = Int64(String(decoding: data, as: UTF8.self)) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
}
