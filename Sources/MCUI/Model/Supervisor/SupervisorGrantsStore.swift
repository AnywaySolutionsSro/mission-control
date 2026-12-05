import Foundation
import MCProtocol
import Observation

/// The standing grants as this client knows them (assistant spec §7.3): whether the host has
/// them switched on, the live grants the chip shows, the sessions a grant started, the
/// activity list, and the grant sheet the user is filling in.
@MainActor
@Observable
public final class SupervisorGrantsStore {
    public internal(set) var state = GrantsState.off
    /// The audit as last asked for (Settings › Supervisor › Activity), newest first.
    public internal(set) var activity: [GrantActivity] = []
    /// The sheet the user fills in; nil while none is open.
    public internal(set) var sheet: GrantSheetDraft?
    /// The session a card's End session was pressed for once; a second press ends it.
    public internal(set) var endingSession: String?
    /// A grant was sent and the host has not answered yet.
    public internal(set) var giving = false
    /// `openGrants` was sent on this link.
    var isOpenOnHost = false
    /// Revokes asked for while the link was down (Z3 I4): each is sent the moment the link
    /// returns (`AppModel.flushPendingRevokes`), oldest first. Kept in `memory` too, so a quit
    /// before the link returns still sends them after the next start.
    public internal(set) var pendingRevokes: [PendingRevoke] = [] {
        didSet { memory?.save(pendingRevokes) }
    }
    /// Where the pending revokes are kept across launches; nil keeps them in memory only.
    @ObservationIgnored var memory: PendingRevokeMemory?
    /// Which Studio this client talks to (`AppModel.useHostIdentity`); nil until it is known.
    public internal(set) var hostIdentity: String?
    /// The host's `grants` answer arrived on this link: what the chip shows is current.
    public internal(set) var isCurrent = false
    /// Touch ID or the Mac's password, asked before a grant is given where no approval key
    /// signs it. Nil: no grant can be given from this client.
    @ObservationIgnored public var authenticator: (any DeviceAuthenticating)?

    public init() {}

    /// Takes the host's grants and activity; false for any other message.
    func apply(_ message: ServerMessage) -> Bool {
        switch message {
        case .grants(let state):
            let before = Set(self.state.live.map(\.id))
            self.state = state
            isCurrent = true
            if !state.enabled { close() }
            // The grant this client is giving arrived: the host took it.
            if giving, let asked = sheet?.draft, state.live.contains(where: { !before.contains($0.id) && Self.matches($0, asked) }) {
                close()
            }
            return true
        case .auditEntries(let rows):
            activity = rows
            return true
        default:
            return false
        }
    }

    static func matches(_ grant: SupervisorGrant, _ draft: GrantDraft) -> Bool {
        grant.scope == draft.scope && grant.projectPath == draft.projectPath && grant.goalId == draft.goalId
    }

    /// The link went down: the host forgets this client's subscription.
    func linkLost() {
        isOpenOnHost = false
        giving = false
        isCurrent = false
    }

    /// Takes the revokes `memory` kept from an earlier launch, and keeps new ones there.
    func use(_ memory: PendingRevokeMemory) {
        self.memory = memory
        let kept = memory.load()
        for revoke in kept { queue(revoke) }
    }

    /// The grants the host says are live, the soonest to end first. This Mac's clock never hides
    /// one: the host ends grants and says so.
    public var live: [SupervisorGrant] {
        state.live.filter { $0.revokedAt == nil }.sorted { $0.expiresAt < $1.expiresAt }
    }

    /// The session grant-started proposal `id` began, if any.
    public func session(startedBy id: UUID) -> String? {
        state.starts.first { $0.proposalId == id }?.sessionId
    }

    /// Whether the session is the Supervisor's ("by Supervisor"): a grant started it, or sent a
    /// message to it or controlled it.
    public func startedByGrant(_ sessionId: String) -> Bool {
        state.sessions.contains(sessionId)
    }

    func open(_ draft: GrantSheetDraft) {
        sheet = draft
    }

    func close() {
        sheet = nil
        giving = false
    }

    func update(_ draft: GrantSheetDraft) {
        guard sheet != nil, !giving else { return }
        sheet = draft
    }

    func beginGiving() -> Bool {
        guard !giving else { return false }
        giving = true
        return true
    }

    func refused() {
        giving = false
    }

    /// The most revokes kept for the link's return.
    nonisolated static let maxPendingRevokes = 64

    /// Keeps `revoke` to send when the link returns, once per grant and choice.
    func queue(_ revoke: PendingRevoke) {
        guard !pendingRevokes.contains(where: { $0.id == revoke.id && $0.interruptSessions == revoke.interruptSessions }) else { return }
        pendingRevokes = Array((pendingRevokes + [revoke]).suffix(Self.maxPendingRevokes))
    }

    /// Keeps only the pending revokes `isKept` says to keep, asked oldest first.
    func keepPendingRevokes(_ isKept: (PendingRevoke) -> Bool) {
        pendingRevokes = pendingRevokes.filter(isKept)
    }
}

/// A revoke of one grant asked for while the link was down, with when it was asked and the
/// Studio it was asked of. "Revoke all" keeps one per grant shown at the press.
public struct PendingRevoke: Codable, Equatable, Sendable {
    /// A grant lives at most 8 hours (`SupervisorGrant.Limits`): an older revoke has nothing left to end.
    public static let maxAge: TimeInterval = 8 * 3_600

    public let id: UUID
    public let interruptSessions: Bool
    public let at: Date
    /// The Studio it is for (`SupervisorGrantsStore.hostIdentity`).
    public let host: String

    /// Whether it may still be sent to `host` at `now`: the same, known Studio, within `maxAge`
    /// (a time ahead of `now` counts as too old: the clock moved).
    func isFor(host current: String?, at now: Date) -> Bool {
        guard let current, current == host else { return false }
        let age = now.timeIntervalSince(at)
        return age >= 0 && age <= Self.maxAge
    }
}

/// The pending revokes across launches, in the app's defaults. What does not read is none.
public struct PendingRevokeMemory: @unchecked Sendable {
    static let key = "MissionControl.pendingGrantRevokes"

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> [PendingRevoke] {
        let revokes = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([PendingRevoke].self, from: $0) } ?? []
        return Array(revokes.prefix(SupervisorGrantsStore.maxPendingRevokes))
    }

    func save(_ revokes: [PendingRevoke]) {
        guard !revokes.isEmpty, let data = try? JSONEncoder().encode(revokes) else { return defaults.removeObject(forKey: Self.key) }
        defaults.set(data, forKey: Self.key)
    }
}

/// What the grant sheet holds while the user fills it in. Only the user's choices: the host
/// gives the grant its id and times.
public struct GrantSheetDraft: Equatable, Sendable {
    public var kind: SupervisorGrant.Scope.Kind
    public let projectPath: String
    public let goalId: UUID?
    /// The goal's title, shown on the sheet.
    public let goalTitle: String?
    /// Sessions (1–6) or messages an hour (1–12).
    public var count: Int
    public var allowsRules: Bool
    public var worktreeOnly: Bool
    /// 1 to 8.
    public var hours: Int

    public init(kind: SupervisorGrant.Scope.Kind = .startSessions, projectPath: String, goalId: UUID? = nil, goalTitle: String? = nil) {
        self.kind = kind
        self.projectPath = projectPath
        self.goalId = goalId
        self.goalTitle = goalTitle
        count = kind == .messageOwnSessions ? 4 : 1
        allowsRules = false
        worktreeOnly = true
        hours = SupervisorGrant.Limits.defaultDurationSeconds / 3_600
    }

    /// The sheet filled in from a grant the Supervisor proposed: the user still reviews and gives it.
    public init(proposed draft: GrantDraft, goalTitle: String?) {
        self.init(kind: draft.scope.kind, projectPath: draft.projectPath, goalId: draft.goalId, goalTitle: goalTitle)
        hours = min(max((draft.durationSeconds + 3_599) / 3_600, 1), 8)
        switch draft.scope {
        case .startSessions(let max, let modes, let worktreeOnly):
            (count, allowsRules, self.worktreeOnly) = (max, modes.contains(.rules), worktreeOnly)
        case .messageOwnSessions(let maxPerHour):
            count = maxPerHour
        case .controlOwnSessions:
            break
        }
    }

    /// The counts the sheet offers for its kind.
    public var counts: ClosedRange<Int> {
        kind == .messageOwnSessions ? SupervisorGrant.Limits.messagesPerHour : SupervisorGrant.Limits.sessions
    }

    public var scope: SupervisorGrant.Scope {
        switch kind {
        case .startSessions: .startSessions(max: count, modes: allowsRules ? [.plan, .rules] : [.plan], worktreeOnly: worktreeOnly)
        case .messageOwnSessions: .messageOwnSessions(maxPerHour: count)
        case .controlOwnSessions: .controlOwnSessions
        }
    }

    /// The grant the host is sent; nil when a value is outside its limits.
    public var draft: GrantDraft? {
        guard (1...8).contains(hours) else { return nil }
        return GrantDraft(scope: scope, projectPath: projectPath, goalId: goalId, durationSeconds: hours * 3_600)
    }
}
