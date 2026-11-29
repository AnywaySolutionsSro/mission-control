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

    /// Ends the loop and kills every check process still running (at quit).
    public nonisolated func stopInitiative() {
        initiativeLoop.stop()
    }

    /// One tick: the check due next (if the Studio's state allows it), then, when the Studio
    /// is quiet, a scheduled ideas run if one is due, then a push of every subscribed
    /// project's feed that changed. A tick while another runs does nothing. While
    /// a housekeeping scan runs the Studio is not quiet, and no check is forced.
    func initiativeTick() async {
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
        initiative.ticking = false
        pushChangedFeeds()
    }

    /// Sends the project state to each project's subscribers whose feed is not the one they
    /// were last sent. Each feed is built once.
    func pushChangedFeeds() {
        let open = Set(subscribers.filter { !$0.value.isEmpty }.keys)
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

    /// The new ideas of the project (or of every project), unless muted, as feed items: the
    /// newest `SuggestionStore.maxShown`, with the count of the rest.
    private func ideaSuggestions(projectPath: String?, feed: SuggestionStore) throws -> (items: [Suggestion], more: Int) {
        let mutes = try feed.rawMutes().filter { $0.kind == Suggestion.Kind.idea.rawValue }
        guard !mutes.contains(where: { $0.subject == nil }) else { return ([], 0) }
        let muted = Set(mutes.compactMap(\.subject))
        if let projectPath {
            let ideas = try ledger.openIdeas(projectPath: projectPath).filter { $0.status == .new && !muted.contains($0.id.uuidString) }
            return (ideas.prefix(SuggestionStore.maxShown).map(Self.suggestion), max(0, ideas.count - SuggestionStore.maxShown))
        }
        let ids = try newIdeaIds().filter { !muted.contains($0) }
        let ideas = try ids.prefix(SuggestionStore.maxShown).compactMap(UUID.init(uuidString:)).compactMap { try ledger.idea(id: $0) }
        return (ideas.map(Self.suggestion), max(0, ids.count - SuggestionStore.maxShown))
    }

    /// The ids of every project's new ideas, newest first.
    private func newIdeaIds() throws -> [String] {
        try sessions.withDatabase { db in
            try db.query("SELECT id FROM supervisor_ideas WHERE status = 'new' ORDER BY created_at DESC, rowid DESC") { try $0.text(0) }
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
    /// bidi and hidden characters removed), within the store's byte limits.
    static func cleaned(_ item: Suggestion) -> Suggestion {
        func line(_ text: String, _ maxBytes: Int) -> String {
            SupervisorText.bounded(TextSanitizer.plain(text, maxLength: maxBytes), maxBytes: maxBytes)
        }
        return Suggestion(
            id: item.id, kind: item.kind, subject: item.subject, projectPath: item.projectPath,
            title: line(item.title, SuggestionStore.maxTitleBytes), detail: line(item.detail, SuggestionStore.maxDetailBytes),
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
