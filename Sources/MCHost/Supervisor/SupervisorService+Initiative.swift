import Foundation
import MCProtocol

/// The initiative loop (spec §17): the checks at quiet moments, then the feeds that changed
/// go to the clients that have a project open. Checks need no API key and spend nothing.
extension SupervisorService {
    /// The state at start: the schedule continues from the runs saved before a restart.
    static func initiativeState(_ setup: InitiativeSetup?, store: Store, now: Date, log: @escaping @Sendable (String) -> Void) -> InitiativeState {
        guard let setup else { return InitiativeState(runner: nil, schedule: CheckSchedule(intervals: [:], startedAt: now)) }
        let runner = InitiativeRunner(
            checks: setup.checks, runner: setup.runner, tools: setup.tools, store: SuggestionStore(store: store), log: log)
        var saved: [String: CheckSchedule.Run] = [:]
        do {
            saved = try InitiativeRuns.load(store)
        } catch {
            log("initiative: cannot read when the checks last ran: \(error)")
        }
        return InitiativeState(runner: runner, schedule: runner.schedule(startedAt: now, lastRuns: saved))
    }

    /// Ends the loop and kills every check process still running, and cancels the board's
    /// review counts (at quit).
    public nonisolated func stopInitiative() {
        initiativeLoop.stop()
        Task { await self.cancelReviewCounts() }
    }

    /// One tick: the check due next (if the Studio's state allows it), then, when the Studio
    /// is quiet, a scheduled ideas run if one is due, then the followed goals' look and a
    /// briefing if one is due, then a push of every subscribed project's feed that changed.
    /// A tick while another runs does nothing. While a housekeeping scan runs the Studio is
    /// not quiet, and no check is forced.
    func initiativeTick() async {
        // Grants that ran out or lost their project end even when no check runs.
        await sweepGrants()
        pruneHistoryIfDue()
        guard let runner = initiative.runner, !initiative.ticking else { return }
        initiative.ticking = true
        let heavyWork = await app.heavyWork()
        let isQuiet = heavyWork ? false : await app.quiet()
        var schedule = initiative.schedule
        _ = await runner.runDue(&schedule, now: clock(), isQuiet: isQuiet, heavyWork: heavyWork)
        if schedule != initiative.schedule {
            initiative.schedule = schedule
            do {
                try InitiativeRuns.save(schedule.lastRuns, to: sessions)
            } catch {
                log("initiative: cannot save when the checks last ran: \(error)")
            }
        }
        // Scheduled ideas only at a quiet moment, never forced (`SupervisorService+Scheduled`).
        // The check may have taken a while: the Studio is asked again first.
        if isQuiet, await !app.heavyWork(), await app.quiet() { _ = await runScheduledIdeasIfDue() }
        // What changed in the board's work, and the wakes it may start (`SupervisorService+Events`).
        await followTick()
        // The daily or weekly briefing, when one is due (`SupervisorService+Briefing`).
        _ = await briefingTick()
        initiative.ticking = false
        pushChangedFeeds()
    }

    /// Sends the project state to each project's subscribers whose feed is not the one they
    /// were last sent. Each feed is built once.
    func pushChangedFeeds() {
        pushHomeFeed()
        let open = Set(subscribers.filter { !$0.value.isEmpty && !Self.feedKeys.contains($0.key) }.keys)
        initiative.sentFeeds = initiative.sentFeeds.filter { open.contains($0.key) }
        for path in open.sorted() {
            let feed = suggestions(projectPath: path).items
            guard feed != initiative.sentFeeds[path], let state = try? state(of: path, feed: feed) else { continue }
            send(state)
        }
    }

    /// Broadcasts a project's state and records the feed its subscribers now have.
    func send(_ state: ProjectSupervisorState) {
        initiative.sentFeeds[state.projectPath] = state.suggestions
        broadcast(.projectState(state), to: state.projectPath)
    }

    /// The feed: a project's items (its ideas among them) when `projectPath` is given, else
    /// everything. Urgent first, then soon, then the oldest; at most `SuggestionStore.maxShown`,
    /// with the count of the rest. Every title and detail is cleaned and bounded. An
    /// unreadable store gives an empty feed (logged).
    func suggestions(projectPath: String?) -> (items: [Suggestion], more: Int) {
        let feed = SuggestionStore(store: sessions)
        do {
            let checked = try feed.visible(now: clock(), projectPath: projectPath)
            let ideas = try ideaSuggestions(projectPath: projectPath, feed: feed)
            let merged = (checked.items + ideas.items).map(Self.cleaned).sorted(by: Self.feedOrder)
            let shown = Array(merged.prefix(SuggestionStore.maxShown))
            return (shown, checked.more + ideas.more + merged.count - shown.count)
        } catch {
            log("supervisor: cannot read the suggestions: \(error)")
            return ([], 0)
        }
    }

    /// The new ideas of the project (or of every project), as feed items: the newest
    /// `SuggestionStore.maxShown`, with the count of the rest. Left out: ideas muted as a
    /// kind, one by one, or by project (a mute whose subject is the project's path), and
    /// ideas snoozed until later.
    private func ideaSuggestions(projectPath: String?, feed: SuggestionStore) throws -> (items: [Suggestion], more: Int) {
        let mutes = try feed.rawMutes().filter { $0.kind == Suggestion.Kind.idea.rawValue }
        guard !mutes.contains(where: { $0.subject == nil }) else { return ([], 0) }
        let hidden = Set(mutes.compactMap(\.subject)).union(try snoozedIdeas())
        if let projectPath {
            guard !hidden.contains(projectPath) else { return ([], 0) }
            let ideas = try ledger.openIdeas(projectPath: projectPath).filter { $0.status == .new && !hidden.contains($0.id.uuidString) }
            return (ideas.prefix(SuggestionStore.maxShown).map(Self.suggestion), max(0, ideas.count - SuggestionStore.maxShown))
        }
        let ids = try newIdeaIds().filter { !hidden.contains($0.id) && !hidden.contains($0.projectPath) }.map(\.id)
        let ideas = try ids.prefix(SuggestionStore.maxShown).compactMap(UUID.init(uuidString:)).compactMap { try ledger.idea(id: $0) }
        return (ideas.map(Self.suggestion), max(0, ids.count - SuggestionStore.maxShown))
    }

    /// The ids and projects of every project's new ideas, newest first.
    private func newIdeaIds() throws -> [(id: String, projectPath: String)] {
        try sessions.withDatabase { db in
            try db.query(
                "SELECT id, project_path FROM supervisor_ideas WHERE status = 'new' ORDER BY created_at DESC, rowid DESC"
            ) { (try $0.text(0), try $0.text(1)) }
        }
    }

    /// The ids of the ideas snoozed past now (`snoozeIdea`).
    private func snoozedIdeas() throws -> Set<String> {
        try sessions.withDatabase { db in
            Set(try db.query(
                "SELECT subject FROM supervisor_suggestions WHERE kind = ? AND snoozed_until > ?",
                [.text(Suggestion.Kind.idea.rawValue), .real(clock().timeIntervalSince1970)]
            ) { try $0.text(0) })
        }
    }

    static func suggestion(_ idea: SupervisorIdea) -> Suggestion {
        let subject = idea.id.uuidString
        return Suggestion(
            id: Suggestion.id(kind: .idea, subject: subject), kind: .idea, subject: subject, projectPath: idea.projectPath,
            title: idea.title, detail: idea.rationale, urgency: .info, facts: subject, action: .openIdea(idea.id),
            firstSeen: idea.createdAt)
    }

    /// The item with its title and detail as one clean line each (escape sequences, control,
    /// bidi and hidden characters removed), within the store's byte limits. A weekly briefing's
    /// detail is two such lines: its text, then the host's figures (`Suggestion.briefingParts`).
    static func cleaned(_ item: Suggestion) -> Suggestion {
        func line(_ text: String, _ maxBytes: Int) -> String {
            SupervisorText.bounded(TextSanitizer.plain(text, maxLength: maxBytes), maxBytes: maxBytes)
        }
        // A weekly briefing keeps its figures on their own line: each part is cleaned to one line.
        let parts = item.briefingParts
        let maxDetail = SuggestionStore.maxDetailBytes
        let detail = parts.figures.map { raw in
            let figures = line(raw, maxDetail / 2)
            return line(parts.text, maxDetail - figures.utf8.count - 1) + Suggestion.figuresSeparator + figures
        } ?? line(item.detail, maxDetail)
        return Suggestion(
            id: item.id, kind: item.kind, subject: item.subject, projectPath: item.projectPath,
            title: line(item.title, SuggestionStore.maxTitleBytes), detail: detail,
            urgency: item.urgency, facts: item.facts, action: item.action, firstSeen: item.firstSeen)
    }

    /// Urgent, then soon, then the oldest; ties by id.
    static func feedOrder(_ lhs: Suggestion, _ rhs: Suggestion) -> Bool {
        if lhs.urgency != rhs.urgency { return lhs.urgency > rhs.urgency }
        return (lhs.firstSeen, lhs.id) < (rhs.firstSeen, rhs.id)
    }

    // MARK: - Test hooks

    /// How many projects' feeds the service remembers sending.
    var sentFeedCount: Int { initiative.sentFeeds.count }
    /// Whether the service runs initiative checks.
    var hasChecks: Bool { initiative.runner != nil }
}

/// Acting on the feed (spec §17.3, §17.4): open it, dismiss, snooze, mute, run an update,
/// open Software Update. Each is one click of the user; every change reaches every client
/// that shows the feed.
extension SupervisorService {
    /// The subscribers' key of the whole feed (`openSuggestions`): no project path holds NUL.
    static let suggestionsKey = "\u{0}suggestions"
    /// Keys of `subscribers` that are not projects.
    static let feedKeys: Set<String> = [globalKey, suggestionsKey, boardKey]
    static let snoozeRefusal = "snooze is 1 day or 1 week"
    static let unknownSuggestion = "unknown suggestion"
    /// A longer id names no suggestion: an id is a kind and a subject of at most 256 bytes.
    static let maxSuggestionIdBytes = 512
    /// A longer mute subject is refused; at most `maxMutesSent` mutes go to a client.
    static let maxMuteSubjectBytes = 512
    /// At most this many mutes exist, so Settings can always list them all.
    static let maxMutesSent = 200
    static let tooManyMutes = "unmute something first"
    static let idTooLong = "suggestion id too long"

    func handleSuggestions(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        switch message {
        case .openSuggestions:
            guard let client else { return [.error("no client channel")] }
            subscribers[Self.suggestionsKey, default: [:]][client.id] = client
            let feed = homeFeed()
            sentHome = feed
            return [feed]
        case .dismissSuggestion(let id):
            guard id.utf8.count <= Self.maxSuggestionIdBytes else { return [.error(Self.idTooLong)] }
            return changeFeed { try dismissSuggestion(id) }
        case .snoozeSuggestion(let id, let days):
            guard id.utf8.count <= Self.maxSuggestionIdBytes else { return [.error(Self.idTooLong)] }
            guard days == 1 || days == 7 else { return [.error(Self.snoozeRefusal)] }
            return changeFeed { try snoozeSuggestion(id, days: days) }
        case .muteSuggestions(let kind, let subject, let muted):
            return changeFeed { try mute(kind: kind, subject: subject, muted: muted) }
        case .runSuggestedUpdate(let id, let facts, _):
            return startUpdate(id, facts: facts, client: client)
        case .openSoftwareUpdate:
            guard let updates else { return [.error(Self.updatesUnavailable)] }
            return await updates.openSoftwareUpdate() ? [] : [.error("Software Update could not be opened")]
        case .closeSuggestions:
            subscribers[Self.suggestionsKey]?[client?.id ?? UUID()] = nil
            return []
        default:
            return [.error("not a suggestions message")]
        }
    }

    static let updatesUnavailable = "updates are not available on this host"

    /// The whole feed with the mutes, as clients get it.
    func homeFeed() -> ServerMessage {
        let feed = suggestions(projectPath: nil)
        let mutes: [SuggestionMute]
        do {
            mutes = try SuggestionStore(store: sessions).mutes().prefix(Self.maxMutesSent).map { SuggestionMute(kind: $0.kind, subject: $0.subject) }
        } catch {
            log("supervisor: cannot read the suggestion mutes: \(error)")
            mutes = []
        }
        return .suggestions(items: feed.items, more: feed.more, mutes: mutes)
    }

    /// Sends the whole feed to the clients that opened it, when it is not what they have.
    func pushHomeFeed() {
        guard subscribers[Self.suggestionsKey]?.isEmpty == false else {
            sentHome = nil
            return
        }
        let feed = homeFeed()
        guard feed != sentHome else { return }
        sentHome = feed
        broadcast(feed, to: Self.suggestionsKey)
    }

    /// Applies one change of the user's; then every feed that changed goes out. `change`
    /// returns a refusal, or nil when it applied.
    private func changeFeed(_ change: () throws -> String?) -> [ServerMessage] {
        do {
            if let refusal = try change() { return [.error(refusal)] }
        } catch {
            log("supervisor: cannot change the suggestions: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        pushChangedFeeds()
        return []
    }

    /// The idea an `"idea:<uuid>"` id names, or nil for any other id.
    private func ideaId(_ id: String) -> UUID? {
        let prefix = Suggestion.Kind.idea.rawValue + ":"
        guard id.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(prefix.count)))
    }

    private func dismissSuggestion(_ id: String) throws -> String? {
        if let idea = ideaId(id) {
            guard try ledger.idea(id: idea) != nil else { return Self.unknownSuggestion }
            if case .error(let reason)? = dismiss(idea, reason: nil).first { return reason }
            return nil
        }
        return try SuggestionStore(store: sessions).dismiss(id) ? nil : Self.unknownSuggestion
    }

    private func snoozeSuggestion(_ id: String, days: Int) throws -> String? {
        let until = clock().addingTimeInterval(TimeInterval(days) * 86_400)
        if let ideaId = ideaId(id) {
            guard let idea = try ledger.idea(id: ideaId), idea.status == .new else { return Self.unknownSuggestion }
            try snoozeIdea(idea, until: until)
            return nil
        }
        return try SuggestionStore(store: sessions).snooze(id, until: until) ? nil : Self.unknownSuggestion
    }

    /// An idea is not a check's item: its snooze is a row no check reports (`reported` 0), so
    /// it never shows by itself, and the store forgets it a week after. The feed and the
    /// scheduled ideas (`ideasPaused`) read it.
    private func snoozeIdea(_ idea: SupervisorIdea, until: Date) throws {
        let now = SQLValue.real(clock().timeIntervalSince1970)
        let subject = idea.id.uuidString
        try sessions.withDatabase { db in
            try db.execute(
                """
                INSERT INTO supervisor_suggestions
                    (id, kind, subject, project_path, title, detail, urgency, facts, action, first_seen, reported,
                     unreported_since, snoozed_until)
                VALUES (?, ?, ?, ?, '', '', ?, ?, '{"type":"none"}', ?, 0, ?, ?)
                ON CONFLICT (id) DO UPDATE SET snoozed_until = excluded.snoozed_until, unreported_since = excluded.unreported_since
                """,
                [.text(Suggestion.id(kind: .idea, subject: subject)), .text(Suggestion.Kind.idea.rawValue), .text(subject),
                 .text(idea.projectPath), .text(Suggestion.Urgency.info.rawValue), .text(subject), now, now,
                 .real(until.timeIntervalSince1970)])
        }
    }

    private func mute(kind: Suggestion.Kind, subject: String?, muted: Bool) throws -> String? {
        guard kind != .unknown else { return "unknown kind" }
        if let subject {
            guard !subject.isEmpty, subject.utf8.count <= Self.maxMuteSubjectBytes, !SupervisorText.hasHiddenScalars(subject),
                  !subject.contains(where: \.isNewline)
            else { return "invalid subject" }
        }
        let feed = SuggestionStore(store: sessions)
        guard muted else {
            try feed.unmute(kind: kind, subject: subject)
            return nil
        }
        let existing = try feed.rawMutes()
        let isNew = !existing.contains { $0.kind == kind.rawValue && $0.subject == subject }
        if isNew, existing.count >= Self.maxMutesSent { return Self.tooManyMutes }
        try feed.mute(kind: kind, subject: subject)
        return nil
    }

    // MARK: - Updates

    /// Starts the update of item `id` (spec §17.4) and answers `running`; its progress and
    /// its end go to the requesting client and to every client showing the feed. Refused,
    /// with nothing run, when the item is unknown, not a package update, or its stored facts
    /// are not `facts`, those its card showed. Another update in flight, an over-long id or
    /// an unreadable store are errors, so the running row keeps its state. The stored item
    /// gives only its kind, subject, facts and the command its card showed: `UpdateRunner`
    /// builds the command itself and runs it only when it matches.
    func startUpdate(_ id: String, facts: String, client: ClientOutbox?) -> [ServerMessage] {
        guard let updates else { return [.error(Self.updatesUnavailable)] }
        func refused(_ reason: String) -> [ServerMessage] { [.updateProgress(id: id, state: .refused(reason), logTail: "")] }
        guard id.utf8.count <= Self.maxSuggestionIdBytes else { return [.error(Self.idTooLong)] }
        guard updating == nil, !updates.gate.isRunning else { return [.error(UpdateRunner.Refusal.busy)] }
        let item: Suggestion?
        do {
            item = try storedItem(id)
        } catch {
            log("supervisor: cannot read the suggestion to update: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        guard let item else { return refused(UpdateRunner.Refusal.unknown) }
        guard UpdatePlan(kind: item.kind) != nil else { return refused(UpdateRunner.refusal(for: item.kind)) }
        guard let check = updateChecks.first(where: { $0.kinds.contains(item.kind) }) else {
            return refused(UpdateRunner.Refusal.notRunnable)
        }
        // A check changed the item after the card was drawn: the user saw other versions.
        // Compared by bytes: two spellings Unicode calls equal are not the same facts.
        guard item.facts.utf8.elementsEqual(facts.utf8) else { return refused(UpdateRunner.Refusal.changed) }
        updating = id
        let recheck = RecordingCheck(check)
        let recipients = Array(subscribers[Self.suggestionsKey]?.values ?? [:].values).filter { $0.id != client?.id }
            + (client.map { [$0] } ?? [])
        let send: @Sendable (ServerMessage) -> Void = { message in recipients.forEach { _ = $0.send(message) } }
        let lastLog = UpdateLog()
        updateTask = Task {
            let state = await updates.run(item, recheck: recheck) { log in
                lastLog.set(log)
                send(.updateProgress(id: id, state: .running, logTail: log))
            }
            send(.updateProgress(id: id, state: state, logTail: lastLog.value))
            finishUpdate(item, state: state, recheck: recheck)
        }
        return [.updateProgress(id: id, state: .running, logTail: "")]
    }

    /// The update ended: the feed takes what the re-check found (without the package just
    /// updated), and goes to whoever shows it.
    private func finishUpdate(_ item: Suggestion, state: UpdateState, recheck: RecordingCheck) {
        updating = nil
        let feed = SuggestionStore(store: sessions)
        do {
            switch recheck.result {
            case .facts(let facts, _)?:
                let kept = state == .succeeded ? facts.filter { $0.id != item.id } : facts
                for kind in recheck.kinds { try feed.replace(kind: kind, with: kept.filter { $0.kind == kind }, now: clock()) }
            case .notInstalled?:
                for kind in recheck.kinds { try feed.replace(kind: kind, with: [], now: clock()) }
            case .failed?, .notReady?, nil:
                break
            }
        } catch {
            log("supervisor: cannot refresh the suggestions after an update: \(error)")
        }
        pushChangedFeeds()
    }

    /// The item as stored, with only what an update needs: kind, subject, facts and action.
    /// Nil unless the last check of its kind reported it.
    private func storedItem(_ id: String) throws -> Suggestion? {
        try sessions.withDatabase { db in
            try db.query(
                "SELECT kind, subject, facts, action FROM supervisor_suggestions WHERE id = ? AND reported = 1", [.text(id)]
            ) { row in
                let action = (try? JSONDecoder().decode(Suggestion.Action.self, from: Data(try row.text(3).utf8))) ?? .none
                return Suggestion(
                    id: id, kind: Suggestion.Kind(rawValue: try row.text(0)) ?? .unknown, subject: try row.text(1),
                    projectPath: nil, title: "", detail: "", urgency: .info, facts: try row.text(2), action: action,
                    firstSeen: clock())
            }.first
        }
    }

    /// Waits until the update in flight, if any, has ended (tests).
    func waitForUpdate() async {
        await updateTask?.value
    }
}
