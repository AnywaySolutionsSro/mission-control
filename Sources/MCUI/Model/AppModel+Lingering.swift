import MCProtocol

/// What the host last listed of the agents that run on the Studio without Octopod
/// (`LingeringSession`), and the Ends this window sent and has no answer to yet.
public struct LingeringStore: Equatable, Sendable {
    public internal(set) var sessions: [LingeringSession] = []
    /// Ids whose End was sent: their buttons wait for the host's next list.
    public internal(set) var ending: Set<String> = []
    /// The Studio cannot check for terminal sessions from before the update, and resumes
    /// nothing until a check succeeds or the user continues without it.
    public internal(set) var checkFailed = false
    /// A Retry or a "Continue without checking" was sent and not answered yet.
    public internal(set) var deciding = false

    /// Whether the banner shows.
    public var isShown: Bool { !sessions.isEmpty || checkFailed }

    /// Terminal sessions from before the update.
    public var terminals: [LingeringSession] { sessions.filter { $0.kind == .terminal } }
    /// Agents Octopod cannot take over.
    public var agents: [LingeringSession] { sessions.filter { $0.kind == .agent } }
    /// What End all ends: every item of a kind this client knows.
    public var endable: [LingeringSession] { sessions.filter { $0.kind != .unknown } }
}

/// Agents that run on the Studio without Octopod: the banner's list, End and End all. An
/// End is only ever a click: nothing here ends anything on its own, and the host checks
/// each item again before it ends it.
extension AppModel {
    func applyLingering(_ list: [LingeringSession]) {
        lingering.sessions = LingeringSession.bounded(list)
        lingering.ending = []
    }

    func applyLingeringCheck(failed: Bool) {
        lingering.checkFailed = failed
        lingering.deciding = false
    }

    /// Whether Retry or "Continue without checking" may be pressed now.
    public var canDecideLingeringCheck: Bool {
        connection == .connected && lingering.checkFailed && !lingering.deciding
    }

    /// The banner's Retry: the Studio looks again now.
    public func retryLingeringCheck() {
        guard canDecideLingeringCheck else { return }
        lingering.deciding = true
        onSend(.retryLingeringCheck)
    }

    static let skipCheckReason = "resume conversations without checking for old terminal sessions"

    /// The banner's "Continue without checking": proven first from a laptop (Touch ID);
    /// declining sends nothing.
    public func skipLingeringCheck() {
        guard canDecideLingeringCheck else { return }
        lingering.deciding = true
        let declined: @MainActor () -> Void = { [weak self] in self?.lingering.deciding = false }
        sendProven(.skipLingeringCheck, reason: Self.skipCheckReason, declined: declined) { proof in
            .skipLingeringCheck(proof: proof)
        }
    }

    /// Whether End may be pressed for `item` now.
    public func canEndLingering(_ item: LingeringSession) -> Bool {
        connection == .connected && item.kind != .unknown && !lingering.ending.contains(item.id)
    }

    /// A row's End.
    public func endLingering(_ item: LingeringSession) {
        guard canEndLingering(item), lingering.sessions.contains(item) else { return }
        sendEnd([item.id])
    }

    /// The banner's End all: every item not already being ended.
    public func endAllLingering() {
        let items = lingering.endable.filter(canEndLingering)
        guard !items.isEmpty else { return }
        sendEnd(items.map(\.id))
    }

    static let endLingeringReason = "end an agent that runs on the Studio"

    /// Sends the End, proven first from a laptop (Touch ID) for exactly these ids; declining
    /// sends nothing and frees the buttons.
    private func sendEnd(_ ids: [String]) {
        lingering.ending.formUnion(ids)
        let declined: @MainActor () -> Void = { [weak self] in self?.lingering.ending.subtract(ids) }
        sendProven(.endLingering(ids: ids), reason: Self.endLingeringReason, declined: declined) { proof in
            .endLingeringSessions(ids: ids, proof: proof)
        }
    }

    /// The banner's title: "N terminal sessions from before the update are still running",
    /// and the agents Octopod cannot take over.
    public static func lingeringTitle(terminals: Int, agents: Int) -> String {
        switch (terminals, agents) {
        case (0, 1): "1 agent Octopod cannot take over is still running"
        case (0, _): "\(agents) agents Octopod cannot take over are still running"
        case (1, _): "1 terminal session from before the update is still running"
        default: "\(terminals) terminal sessions from before the update are still running"
        }
    }
}
