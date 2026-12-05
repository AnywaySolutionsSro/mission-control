import Foundation
import MCProtocol
import Observation

/// A key the feed takes while it has the keyboard (spec §17.3): `j`/↓ and `k`/↑ move,
/// Return acts, `d` or ⌫ dismisses, `s` snoozes for a day and `S` for a week. Read from the
/// keyboard in `SuggestionsFeed.swift`.
public enum SuggestionKey: Hashable, Sendable {
    case down, up, act, dismiss, snoozeDay, snoozeWeek
}

/// The supervisor's suggestions feed as the app shows it (spec §17.3): the host's items,
/// the row the keyboard is on, the row whose command is shown, and each update's progress.
/// Nothing here acts by itself: `key(_:)` returns the one message a key sends, and the model
/// sends it (`AppModel+Suggestions`). A key does no other work than this.
@MainActor
@Observable
public final class SuggestionsStore {
    /// The most items and mutes kept, as the host sends at most.
    public nonisolated static let maxItems = 50
    public nonisolated static let maxMutes = 200
    /// The longest id or mute subject the host accepts.
    nonisolated static let maxIdBytes = 512
    /// Updates whose progress is kept (rows that ran, here or on another Mac).
    static let maxRuns = 64
    /// The wire name of `runSuggestedUpdate` (`ClientMessage.requestName`).
    static let runRequest = "runSuggestedUpdate"
    static let dismissRequest = "dismissSuggestion"
    static let snoozeRequest = "snoozeSuggestion"
    static let muteRequest = "muteSuggestions"
    /// Not a request: a swipe's dismissal held back by its Undo toast (`holdDismiss`).
    static let heldDismissal = "held"
    static let softwareUpdateRequest = "openSoftwareUpdate"
    /// A sent update with no answer after this long is let go (`expireStarts`).
    static let startTimeout: TimeInterval = 60
    /// Open Software Update is not sent again within this long of the last one.
    static let softwareUpdateInterval: TimeInterval = 5
    /// The host's text for an update refused because another one runs.
    static let busyText = "another update is running"

    /// The host's items in feed order, plus rows kept to show how their update ended.
    public internal(set) var items: [Suggestion] = []
    public internal(set) var rows: [SuggestionRowModel] = []
    /// Items the host has beyond those sent.
    public internal(set) var more = 0
    public internal(set) var mutes: [SuggestionMute] = []
    public internal(set) var muteRows: [SuggestionMuteRow] = []
    /// The host sent the feed at least once on this link.
    public internal(set) var hasLoaded = false
    /// The row the keyboard is on.
    public var selection: String?
    /// The row whose exact command (or agent update) is shown, waiting for a second Return.
    public internal(set) var armed: String?
    /// The list has the keyboard (its view says so). When its last row leaves, the window
    /// takes the keyboard back (`onKeyboardLeft`), so it is never left nowhere.
    public internal(set) var hasKeyboard = false
    /// Each update's progress by item id.
    public internal(set) var runs: [String: SuggestionRun] = [:]
    /// The row whose command was just copied.
    public internal(set) var copied: String?
    /// The project this feed is about (a project page), or nil for everything (Home).
    public let projectPath: String?
    /// Home's feed only: the open project page's feed (its environment problems; its ideas
    /// have their own cards), built from the project's state.
    public internal(set) var project: SuggestionsStore?

    /// The app follows the whole feed on every link (`AppModel.followSuggestions`); a model
    /// without it (a test's) never asks for it.
    @ObservationIgnored var isFollowed = false
    /// The host's last items, before anything was hidden here.
    @ObservationIgnored var hostItems: [Suggestion] = []
    /// Dismissed, snoozed or muted here, with the request that did it: hidden until the
    /// host's feed leaves them out, or until that request is refused.
    @ObservationIgnored var hiding: [String: String] = [:]
    /// The armed row as it was shown: the second Return sends it only while it is unchanged.
    @ObservationIgnored var armedRow: SuggestionRowModel?
    /// When Open Software Update was last sent, until it is answered or refused.
    @ObservationIgnored var softwareUpdateSentAt: Date?
    /// Puts a command on the pasteboard (`SuggestionPasteboard`; tests use their own).
    @ObservationIgnored var copy: @MainActor (String) -> Void = { _ in }
    /// Opens what a row points at: the Doctor, an idea, the clean-up (`AppModel+Suggestions`).
    @ObservationIgnored var open: @MainActor (SuggestionRowModel) -> Void = { _ in }
    /// The list's last row left while it had the keyboard: the window takes it back.
    @ObservationIgnored var onKeyboardLeft: @MainActor () -> Void = {}
    @ObservationIgnored var clock: @Sendable () -> Date = { Date() }

    public init(projectPath: String? = nil) {
        self.projectPath = projectPath
    }

    /// What the sidebar counts: every item the host has, shown or not.
    public var badgeCount: Int {
        hostItems.count - hiding.count + more
    }

    public var selectedRow: SuggestionRowModel? {
        rows.first { $0.id == selection }
    }

    // MARK: Host messages

    /// The host's feed. Malformed ids and repeats are left out; a row whose update ended
    /// stays where it was until it is dismissed here, so its result can be read.
    func apply(items newItems: [Suggestion], more newMore: Int, mutes newMutes: [SuggestionMute]) {
        var seen = Set<String>()
        let valid = newItems.prefix(Self.maxItems).filter { item in
            (1...Self.maxIdBytes).contains(item.id.utf8.count) && seen.insert(item.id).inserted
        }
        hostItems = valid
        hiding = hiding.filter { seen.contains($0.key) }
        expireStarts()
        more = min(max(newMore, 0), 1_000_000)
        mutes = Array(newMutes.prefix(Self.maxMutes))
        muteRows = mutes.map(SuggestionMuteRow.init)
        hasLoaded = true
        rebuild()
    }

    /// An update's progress. A refusal never replaces a run that is under way: it answers
    /// another click (from here or another Mac), and the running row keeps its state.
    func applyProgress(id: String, state: UpdateState, logTail: String) {
        guard (1...Self.maxIdBytes).contains(id.utf8.count) else { return }
        if case .refused = state, runs[id]?.phase == .running { return }
        if runs[id] == nil, runs.count >= Self.maxRuns {
            let shown = Set(rows.map(\.id))
            runs = runs.filter { $0.value.isActive || shown.contains($0.key) }
            guard runs.count < Self.maxRuns else { return }
        }
        runs[id] = SuggestionRun(state, logTail: logTail)
    }

    /// The host refused a request this feed sent (`HostError`'s request name). An update
    /// still waiting for its answer shows why; a running one keeps its state. A refused
    /// dismissal, snooze or mute shows its row again.
    func requestFailed(_ request: String?, message: String) {
        if request == Self.runRequest || (request == nil && message == Self.busyText) {
            let reason = CardText.plain(message, maxLength: SuggestionLog.reasonLength)
            for (id, run) in runs where run.phase == .starting {
                runs[id] = SuggestionRun(phase: .refused(reason))
            }
        }
        if request == Self.softwareUpdateRequest {
            softwareUpdateSentAt = nil
        }
        // Only the rows that request hid come back.
        if let request, hiding.values.contains(request) {
            hiding = hiding.filter { $0.value != request }
            rebuild()
        }
    }

    /// The person declined Touch ID: the update was never sent.
    func cancelStart(_ id: String) {
        guard runs[id]?.phase == .starting else { return }
        runs[id] = nil
    }

    /// The update left this Mac (after Touch ID): its wait for an answer starts now.
    func noteSent(_ id: String) {
        guard runs[id]?.phase == .starting else { return }
        runs[id] = SuggestionRun(phase: .starting, startedAt: clock())
    }

    /// An update sent and never answered within `startTimeout` is let go: its row offers it
    /// again. A later answer still shows. Checked on every feed and every clock tick.
    func expireStarts() {
        let now = clock()
        for (id, run) in runs where run.phase == .starting {
            guard let started = run.startedAt, !(now.timeIntervalSince(started) < Self.startTimeout) else { continue }
            runs[id] = nil
        }
        if let sent = softwareUpdateSentAt, !(now.timeIntervalSince(sent) < Self.softwareUpdateInterval) {
            softwareUpdateSentAt = nil
        }
    }

    /// The person declined Touch ID for Open Software Update: it may be asked again.
    func cancelSoftwareUpdate() {
        softwareUpdateSentAt = nil
    }

    /// What the list's view reports: it has the keyboard, or lost it.
    public func keyboardChanged(_ has: Bool) {
        hasKeyboard = has
    }

    /// Asks the list's view to take the keyboard (a notification's click on its row).
    func takeKeyboard() {
        hasKeyboard = !rows.isEmpty
    }

    /// The link dropped: what was waiting or running can no longer be followed. The rows stay
    /// (the card does not jump) until the host's feed comes again.
    func linkLost() {
        for (id, run) in runs where run.isActive {
            runs[id] = SuggestionRun(phase: .lost, log: run.log)
        }
        setArmed(nil)
        if !hiding.isEmpty {
            hiding = [:]
            rebuild()
        }
    }

    // MARK: Keys

    /// Moves the keyboard `delta` rows, stopping at either end; leaving a row puts its
    /// command away.
    public func move(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection } ?? (delta > 0 ? -1 : rows.count)
        let next = min(max(index + delta, 0), rows.count - 1)
        select(rows[next].id)
    }

    public func select(_ id: String) {
        guard rows.contains(where: { $0.id == id }) else { return }
        if armed != id { setArmed(nil) }
        if copied != id { copied = nil }
        selection = id
    }

    /// What `key` does: the message to send, or nil when it only moved, showed a command,
    /// copied or opened something here.
    public func key(_ key: SuggestionKey) -> ClientMessage? {
        switch key {
        case .down:
            move(1)
            return nil
        case .up:
            move(-1)
            return nil
        case .act: return act()
        case .dismiss: return remove(Self.dismissRequest) { .dismissSuggestion(id: $0.id) }
        case .snoozeDay: return remove(Self.snoozeRequest) { .snoozeSuggestion(id: $0.id, days: 1) }
        case .snoozeWeek: return remove(Self.snoozeRequest) { .snoozeSuggestion(id: $0.id, days: 7) }
        }
    }

    /// Return on the selected row. An update first shows its exact command and what runs;
    /// the second Return sends what was shown (`armedRow`), once, and never while another
    /// update is under way.
    func act() -> ClientMessage? {
        guard let row = selectedRow else { return nil }
        switch row.action {
        case .run:
            guard runs[row.id]?.isActive != true else { return nil }
            guard let shown = takeArmed(row) else { return nil }
            guard !runs.values.contains(where: \.isActive) else {
                runs[row.id] = SuggestionRun(phase: .refused(Self.busyText))
                return nil
            }
            runs[row.id] = SuggestionRun(phase: .starting, startedAt: clock())
            return .runSuggestedUpdate(id: shown.id, facts: shown.facts)
        case .agent(let agent):
            guard let shown = takeArmed(row) else { return nil }
            return .updateAgent(agent: agent, facts: shown.facts)
        case .copy(let command):
            copy(command)
            copied = row.id
            return nil
        case .softwareUpdate:
            expireStarts()
            guard softwareUpdateSentAt == nil else { return nil }
            softwareUpdateSentAt = clock()
            return .openSoftwareUpdate()
        case .cleanup, .doctor, .idea:
            open(row)
            return nil
        case .none, .notExact:
            return nil
        }
    }

    /// The first Return shows the row (and returns nil); the second returns the row as it was
    /// shown and puts it away.
    private func takeArmed(_ row: SuggestionRowModel) -> SuggestionRowModel? {
        guard armed == row.id, let shown = armedRow, shown == row else {
            setArmed(row)
            return nil
        }
        setArmed(nil)
        return shown
    }

    private func setArmed(_ row: SuggestionRowModel?) {
        armed = row?.id
        armedRow = row
    }

    /// Puts a shown command away; false when none was shown.
    public func disarm() -> Bool {
        guard armed != nil else { return false }
        setArmed(nil)
        return true
    }

    /// The selected row leaves at once and the next one takes the keyboard. A row kept only
    /// for its result leaves here alone: the host no longer has it.
    private func remove(_ request: String, _ message: (SuggestionRowModel) -> ClientMessage) -> ClientMessage? {
        guard let row = selectedRow else { return nil }
        let isHosts = hostItems.contains { $0.id == row.id }
        if isHosts {
            hiding[row.id] = request
        }
        runs[row.id] = nil
        rebuild()
        return isHosts ? message(row) : nil
    }

    /// A swipe to the left: the host's row `id` leaves at once, and nothing is sent until its
    /// Undo toast goes (`commitDismiss`) or Undo puts it back (`releaseDismiss`). False for a
    /// row the host no longer has (one kept for its result), which the plain Dismiss removes.
    func holdDismiss(_ id: String) -> Bool {
        guard hostItems.contains(where: { $0.id == id }) else { return false }
        hiding[id] = Self.heldDismissal
        rebuild()
        return true
    }

    /// Undo: a held row comes back as it was, its result with it.
    func releaseDismiss(_ id: String) {
        guard hiding[id] == Self.heldDismissal else { return }
        hiding[id] = nil
        rebuild()
    }

    /// The Undo toast went: the dismissal its menu's Dismiss sends, while the host still has the
    /// row (shown again by a dropped link or not). Nil when the host's feed left it out meanwhile.
    func commitDismiss(_ id: String) -> ClientMessage? {
        guard hostItems.contains(where: { $0.id == id }) else { return nil }
        hiding[id] = Self.dismissRequest
        runs[id] = nil
        rebuild()
        return .dismissSuggestion(id: id)
    }

    /// "Don't suggest this again" for the row's subject, or for its whole kind: its rows leave.
    public func mute(_ row: SuggestionRowModel, wholeKind: Bool) -> ClientMessage? {
        guard row.canMute else { return nil }
        let subject = wholeKind ? nil : row.muteSubject
        guard wholeKind || subject != nil else { return nil }
        for item in hostItems where item.kind == row.kind && (wholeKind || SuggestionRowModel(item).muteSubject == subject) {
            hiding[item.id] = Self.muteRequest
            runs[item.id] = nil
        }
        rebuild()
        return .muteSuggestions(kind: row.kind, subject: subject, muted: true)
    }

    // MARK: Building

    /// The rows from the host's items less those hidden here, keeping the rows whose update
    /// ended at their place, and the keyboard on the same row or the one that took its place.
    func rebuild() {
        let oldIndex = rows.firstIndex { $0.id == selection }
        let shown = hostItems.filter { hiding[$0.id] == nil }
        let shownIds = Set(shown.map(\.id))
        var merged = shown
        for (index, item) in items.enumerated() where !shownIds.contains(item.id) && hiding[item.id] == nil && runs[item.id]?.result != nil {
            merged.insert(item, at: min(index, merged.count))
        }
        items = merged
        rows = merged.map(SuggestionRowModel.init)
        // A shown command whose row went or changed (other facts, another command) is put
        // away: the second Return must send exactly what the person saw.
        if let shown = armedRow, rows.first(where: { $0.id == shown.id }) != shown { setArmed(nil) }
        if rows.isEmpty, hasKeyboard {
            hasKeyboard = false
            onKeyboardLeft()
        }
        guard !rows.contains(where: { $0.id == selection }) else { return }
        selection = rows.isEmpty ? nil : rows[min(oldIndex ?? 0, rows.count - 1)].id
    }
}
