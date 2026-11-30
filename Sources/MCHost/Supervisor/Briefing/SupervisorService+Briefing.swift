import Foundation
import MCProtocol

/// The daily and weekly briefings (assistant spec §8.5, owner decision §16.4). Each initiative
/// tick asks `BriefingSchedule` whether one is due; a due briefing is one `briefing` run with
/// origin `scheduled` (Sonnet, $0.50 cap, 8 requests), so it stops at the budget's warning
/// line. It is offered only `SupervisorTool.briefingTools`, proposes nothing, and its answer
/// becomes one `briefing` feed item, replacing the last. Nothing else is stored or pushed.
extension SupervisorService {
    /// The key a briefing holds in `busy` while it runs: not an absolute path, so no project's.
    static let briefingKey = "mc:briefing"
    /// Projects whose commits one briefing reads, at most.
    static let maxBriefingProjects = 8
    /// Commits read per project, at most, and the bytes of that read's output looked at.
    static let maxBriefingCommits = 20
    static let maxBriefingLogBytes = 8 << 10
    /// The ledger's error of a briefing that gave way to a typed message.
    static let briefingGaveWay = "the briefing gave way to the user's message"

    /// The ledger's project of a briefing of `due`'s kind, so the last of each kind is read
    /// back after a restart: not an absolute path, so no project's (like `ThreadMessage.globalThread`).
    static func briefingRunPath(_ due: BriefingSchedule.Due) -> String {
        "mc:briefing." + due.rawValue
    }

    /// Starts the briefing that is due, if any, and returns its kind. Nothing starts with
    /// briefings off, without a connected client, while a briefing, another scheduled run or
    /// a run the user asked for is in flight, past the day's scheduled ceiling, when the user
    /// dismissed today's item, snoozed or muted either kind, when the budget refuses a
    /// scheduled run (past the warning, no key, the supervisor off), or when the user typed a
    /// message while this decided. A store that cannot be read starts nothing.
    func briefingTick() async -> BriefingSchedule.Due? {
        let claim = userClaims
        guard config.briefings.enabled, !busy.contains(Self.briefingKey), userRuns.isEmpty else { return nil }
        let now = clock()
        let lastDaily: Date?
        let lastWeekly: Date?
        do {
            guard try ledger.scheduledRunsInFlight().isEmpty,
                  BriefingSchedule.hasRoom(scheduledSpentTodayUSD: try ledger.scheduledSpend(since: calendar.startOfDay(for: now)))
            else { return nil }
            lastDaily = try ledger.lastBriefing(Self.briefingRunPath(.daily))
            lastWeekly = try ledger.lastBriefing(Self.briefingRunPath(.weekly))
        } catch {
            log("supervisor: briefings cannot read the ledger: \(error)")
            return nil
        }
        guard let due = BriefingSchedule.due(
            now: now, lastDaily: lastDaily, lastWeekly: lastWeekly, config: config.briefings, calendar: calendar,
            clientActive: subscriberCount > 0),
            !briefingPutAway(now: now),
            await refusal(path: Self.briefingKey, origin: .scheduled) == nil,
            // What may have changed while the refusal was asked: the switch, a message, a client.
            config.briefings.enabled, userClaims == claim, userRuns.isEmpty, subscriberCount > 0
        else { return nil }
        // From the refusal to the launch nothing suspends.
        let since = BriefingSchedule.since(due, now: now, lastDaily: lastDaily, lastWeekly: lastWeekly)
        return launchBriefing(due, since: since)
    }

    /// The feed item's facts: the day it is for (when it began, in seconds), so dismissing
    /// today's ends today's only.
    func briefingFacts(now: Date) -> String {
        "day:\(Int64(calendar.startOfDay(for: now).timeIntervalSince1970))"
    }

    /// Whether the user put the briefings away: today's item of either kind dismissed, either
    /// kind snoozed past now, or the kind muted (whole, or either subject): a daily snooze or
    /// mute stops the weekly one too. A store failure reads as put away.
    private func briefingPutAway(now: Date) -> Bool {
        do {
            let feed = SuggestionStore(store: sessions)
            return try BriefingSchedule.Due.allCases.contains { due in
                try feed.isPutAway(.briefing, subject: due.rawValue, facts: briefingFacts(now: now), kinds: [.briefing], now: now)
            }
        } catch {
            log("supervisor: cannot read the feed for a briefing: \(error)")
            return true
        }
    }

    /// Records the run and starts it in the background. Synchronous: called right after
    /// `refusal` admitted it.
    private func launchBriefing(_ due: BriefingSchedule.Due, since: Date) -> BriefingSchedule.Due? {
        let run = SupervisorStore.Run(
            id: UUID(), projectPath: Self.briefingRunPath(due), kind: .briefing, origin: .scheduled, startedAt: clock())
        do {
            try ledger.begin(run)
        } catch {
            log("supervisor: cannot record a briefing: \(error)")
            return nil
        }
        busy.insert(Self.briefingKey)
        briefingRun = run.id
        runs[run.id] = Task { await self.executeBriefing(run, due: due, since: since) }
        return due
    }

    private func executeBriefing(_ run: SupervisorStore.Run, due: BriefingSchedule.Due, since: Date) async {
        let failure = await performBriefing(run, due: due, since: since)
        if let failure { log("supervisor: the \(due.rawValue) briefing wrote nothing: \(failure)") }
        do {
            try ledger.finish(run.id, status: failure == nil ? "ok" : "error", error: failure, at: clock())
        } catch {
            log("supervisor: cannot finish run \(run.id): \(error)")
        }
        if briefingRun == run.id { briefingRun = nil }
        yieldedBriefings.remove(run.id)
        busy.remove(Self.briefingKey)
        await broadcastBudget()
        runs[run.id] = nil
    }

    /// Nil when the briefing reached the feed, else why not.
    private func performBriefing(_ run: SupervisorStore.Run, due: BriefingSchedule.Due, since: Date) async -> String? {
        let fence = UntrustedFence()
        let listed = await listedProjects()
        let goals: [Goal]
        let running: [SessionInfo]
        do {
            goals = try boardStore.board().map(\.goal).filter { $0.status == .active && $0.follows }
            running = try sessions.sessions()
        } catch {
            return HostErrorText.storeFailure
        }
        let commits = await briefingCommits(goals, projects: listed, since: since)
        let parts = SupervisorTools.registry.promptParts(in: ToolContext(kind: .briefing))
        let task = withHostReads(
            SupervisorTask(
                kind: .briefing, origin: .scheduled,
                system: SupervisorPrompts.briefingSystem(due, fence: fence, tools: parts.tools, guidance: parts.guidance),
                user: SupervisorPrompts.briefing(
                    due, now: run.startedAt, since: since, goals: goals, projects: listed, commits: commits, fence: fence),
                files: nil, fence: fence, allowsProposals: false, projects: listed, sessions: running,
                decisions: recentDecisions(), app: app),
            projects: listed)
        let gate = SupervisorSpendGate(
            reserve: { amount in await self.reserve(amount, for: run) },
            settle: { reserved, charged, usage in await self.settle(run.id, reserved: reserved, charged: charged, usage: usage) })
        // The weekly one ends with the week's figures, in the host's own words: read before the
        // turn, so nothing suspends between the last "gave way" check and the post.
        let figures = due == .weekly ? await metrics()?.sentence : nil
        // A briefing that gave way before its turn began spends nothing.
        if yieldedBriefings.contains(run.id) { return Self.briefingGaveWay }
        let result = await BrainEvent.answer(of: brain.turn(BrainTurn(task, thread: .briefing, origin: .scheduled, gate: gate)))
        // Cancelled or not, a briefing that gave way leaves nothing.
        guard !yieldedBriefings.contains(run.id) else { return Self.briefingGaveWay }
        switch result {
        case .failure(let failure):
            return await note(failure)
        case .success(let answer):
            backoff = 0
            return postBriefing(due, answer: answer.text, figures: figures, now: run.startedAt)
        }
    }

    /// The answer as the one briefing item, cleaned to one line and bounded by the store, then
    /// the host's `figures` when given, on a line of their own (`figuresSeparator`; the answer is
    /// cut to leave them room). The answer, cleaned to one line, can hold no line break, so
    /// nothing it says can pass for the figures. Any earlier briefing item is retired. Nil when
    /// it was posted.
    private func postBriefing(_ due: BriefingSchedule.Due, answer: String, figures: String?, now: Date) -> String? {
        let tail = figures.map { Suggestion.figuresSeparator + $0 } ?? ""
        let text = SupervisorText.line(answer, maxBytes: SuggestionStore.maxDetailBytes - tail.utf8.count)
        guard !text.isEmpty else { return "the briefing was empty" }
        let detail = text + tail
        let fact = SuggestionFact(
            kind: .briefing, subject: due.rawValue, projectPath: nil,
            title: due == .weekly ? "This week's briefing" : "Today's briefing", detail: detail, urgency: .info,
            facts: briefingFacts(now: now), action: .none)
        do {
            let feed = SuggestionStore(store: sessions)
            try feed.post(fact, now: clock())
            try feed.retire(kinds: [.briefing], keeping: [fact.id], now: clock())
        } catch {
            log("supervisor: cannot post a briefing to the feed: \(error)")
            return HostErrorText.storeFailure
        }
        pushChangedFeeds()
        return nil
    }

    /// Per project of the followed goals (listed projects only, at most `maxBriefingProjects`),
    /// its commits since `since`: one fixed `git log` through the hardened git, its subjects
    /// cleaned to one line each. A project whose git fails is listed with no commits.
    private func briefingCommits(_ goals: [Goal], projects: [ProjectInfo], since: Date) async
        -> [(project: ProjectInfo, lines: [String])]
    {
        let paths = Set(goals.compactMap(\.projectPath))
        let followed = projects.filter { paths.contains($0.path) }.prefix(Self.maxBriefingProjects)
        let git = HardenedGit(runner: gatherer.runner, tools: gatherer.tools)
        let command = [
            "log", "-n", String(Self.maxBriefingCommits), "--no-color", "--date=short",
            "--since=@\(Int64(since.timeIntervalSince1970.rounded(.down)))", "--format=%h %ad %s",
        ]
        var result: [(project: ProjectInfo, lines: [String])] = []
        for project in followed {
            guard let run = try? await git.run(command, in: project.path), run.status == 0 else {
                result.append((project, []))
                continue
            }
            let lines = String(decoding: run.stdout.prefix(Self.maxBriefingLogBytes), as: UTF8.self).split(separator: "\n")
            result.append((project, lines.prefix(Self.maxBriefingCommits).map { SupervisorText.line(String($0), maxBytes: 200) }))
        }
        return result
    }

    /// Stops the briefing in flight, if any, because the user typed a message: its turn is
    /// cancelled and its answer dropped; its ledger row is kept, so no other briefing runs today.
    func yieldBriefing() async {
        guard let id = briefingRun else { return }
        briefingRun = nil
        yieldedBriefings.insert(id)
        await brain.cancel(thread: .briefing)
    }
}

extension SupervisorStore {
    /// When the latest briefing recorded under `path` (`SupervisorService.briefingRunPath`)
    /// started, whatever its outcome.
    func lastBriefing(_ path: String) throws -> Date? {
        try store.withDatabase { db in
            try db.query(
                "SELECT MAX(started_at) FROM supervisor_runs WHERE kind = ? AND project_path = ?",
                [.text(SupervisorRunKind.briefing.rawValue), .text(path)]
            ) { $0.optionalReal(0) }[0].map(Date.init(timeIntervalSince1970:))
        }
    }
}
