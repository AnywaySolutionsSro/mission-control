import Foundation
import MCProtocol

/// The native commands of a Codex session (spec §9.2) and the `@` picker's file search.
///
/// - A command runs only because the host asked for it by its `SessionCommand`. Nothing
///   Codex lists (a catalog row, a skill, an answer) starts one.
/// - Every argument is checked before it reaches the wire, and every answer is read by
///   `CodexReplies`: bounded and cleaned. An answer that cannot be read is
///   `refused("unreadable answer")`, never an empty result, and what the session knew
///   before (its servers, terminals, skills) stays as it was.
/// - Each is one or two requests of `CodexMethod`, each with the session's deadline; the
///   write under it is bounded in real time (`CodexSession.write`).
/// - A command that starts a turn or changes the thread (a review, a compaction, a new
///   conversation, a rewind, a fork) runs only between turns, and waits its place behind a
///   message that is being sent.
/// - Whether the user must be present for a command is the engine's decision
///   (`CodexParity.needsPresence`); it is made before `perform` is called.
extension CodexSession {
    static let rewoundText = "The conversation was rewound. Files were not changed."
    static let compactedWithoutInstructions = "Codex compacts without instructions. The conversation is being compacted."
    static let maxReviewBytes = 16 << 10
    static let maxBranchLength = 255
    static let commitLengths = 7...64
    static let turnRunning = "turn running"
    static let modeChanged = "mode changed: send a message first"
    /// What a message for the next turn is refused with after the mode changed mid-turn.
    static let modeChangedMidTurn = "Mode changed: wait for this turn to end, then send"
    /// What the user is told when a turn was stopped because it began under the old mode.
    static let queuedUnderOldMode = "Stopped: this message was queued under the previous mode"
    static let startedUnderOldMode = "Stopped: this turn began under the previous mode"
    static let historyCutWarning = "codex-history-cut"

    /// What the last thread load or `turn/start` told Codex to run with. Codex keeps it
    /// for whatever starts next without a policy of its own (a review, a queued message).
    struct AppliedPolicy: Sendable, Equatable {
        let approval: CodexApprovalPolicy
        let sandbox: CodexSandboxPolicy
        let collaboration: CodexCollaboration
    }

    /// What is read again when Codex says it changed.
    enum FollowUp: Sendable {
        case background, servers, skills
    }

    /// The notifications that mean one of the session's lists is out of date.
    static let followUps: [String: FollowUp] = ["skills/changed": .skills, "mcpServer/oauthLogin/completed": .servers]

    // MARK: Commands

    /// Runs one native command. A command this driver has no request for throws
    /// `unsupported(<its name>)`: Codex has no such function (files are never rewound, MCP
    /// servers are not switched off without writing its configuration), or the engine does
    /// it itself (an export).
    public func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput {
        try requireRunning()
        switch command {
        case .compact(let instructions): return try await compact(instructions)
        case .newConversation: return try await newConversation()
        case .review(let target): return try await review(target)
        case .rewindConversation(let itemId): return try await rewind(to: itemId)
        case .fork(let itemId): return try await fork(at: itemId)
        case .mcpList: return .mcp(try await listServers())
        case .mcpReconnect(let server): return try await reloadServers(asking: server)
        case .mcpLogin(let server): return try await signIn(to: server)
        case .usage: return try await usage()
        case .status: return await status()
        case .hooks: return try readable(CodexReplies.hooks(try await request(.hooksList(cwd: cwd))))
        case .memoryFiles: return CodexReplies.instructions(instructionSources)
        case .stopTask(let id): return try await stopTerminal(id)
        case .cleanBackground:
            _ = try await request(.backgroundTerminalsClean(threadId: thread))
            await reread(.background)
            return .done
        case .reloadSkills:
            try await rereadSkills()
            return .done
        case .goal(let objective): return try await goal(objective)
        case .memoryMode(let on):
            _ = try await request(.memoryModeSet(threadId: thread, on))
            return .done
        case .queueList: return try readable(CodexReplies.queue(try await request(.queueList(threadId: thread))))
        case .queueDelete(let id):
            try await unqueue(try Self.itemId(id))
            return .done
        case .rewindFiles, .mcpToggle, .context, .permissionRules, .taskOutput, .reloadPlugins, .addDirectory, .export, .unknown:
            throw .unsupported(command.name.rawValue)
        }
    }

    /// What a reader made of an answer. An answer it could not read is counted for the log
    /// and refused: the user is told the command failed, not that there is nothing.
    func readable<Value>(_ read: Value?) throws(AgentFailure) -> Value {
        guard let read else { throw unreadable() }
        return read
    }

    func unreadable() -> AgentFailure {
        count("unreadable-answer")
        return .refused("unreadable answer")
    }

    // MARK: The policy that runs

    /// The policy of the mode as it is now and of the folder's trust.
    var currentPolicy: AppliedPolicy {
        let policy = CodexLaunch.policy(mode: mode, folderTrusted: trusted)
        return AppliedPolicy(approval: policy.approval, sandbox: policy.sandbox, collaboration: policy.collaboration)
    }

    /// Refuses when the mode's policy is not the one Codex last got: what starts next
    /// without a policy of its own would run with the old one. A message carries the new one.
    func requireAppliedPolicy() throws(AgentFailure) {
        guard appliedPolicy == currentPolicy else { throw .refused(Self.modeChanged) }
    }

    // MARK: The thread

    /// Runs `work` when no turn runs and no message is being sent; otherwise refuses.
    private func betweenTurns<Value: Sendable>(
        _ work: () async throws(AgentFailure) -> Value
    ) async throws(AgentFailure) -> Value {
        try await enter()
        defer { leave() }
        try requireRunning()
        guard currentTurnId == nil else { throw .refused(Self.turnRunning) }
        return try await work()
    }

    /// A request that is answered before its turn starts: the turn is the user's.
    private func startingTurn(_ method: CodexMethod) async throws(AgentFailure) -> JSONValue {
        awaitingOwnTurn = true
        do {
            return try await request(method)
        } catch {
            awaitingOwnTurn = false
            throw error
        }
    }

    /// `thread/compact/start`. Codex takes no instructions for a compaction: when some were
    /// given, the answer says they were not used.
    private func compact(_ instructions: String?) async throws(AgentFailure) -> CommandOutput {
        _ = try await betweenTurns { () async throws(AgentFailure) -> JSONValue in
            awaitingCompaction = true
            return try await startingTurn(.threadCompactStart(id: thread))
        }
        let given = (instructions ?? "").contains { !$0.isWhitespace }
        return given ? .text(Self.compactedWithoutInstructions) : .done
    }

    /// `review/start`, inline on the session's thread. The target is the user's: a branch
    /// or a commit is a plain name, never an option, and the instructions are bounded. The
    /// request carries no policy, so it is refused while the mode's policy is not the one
    /// Codex last got.
    private func review(_ target: ReviewTarget) async throws(AgentFailure) -> CommandOutput {
        guard Self.isReviewable(target) else { throw .refused("review target") }
        _ = try await betweenTurns { () async throws(AgentFailure) -> JSONValue in
            try requireAppliedPolicy()
            return try await startingTurn(.reviewStart(threadId: thread, target))
        }
        return .done
    }

    static func isReviewable(_ target: ReviewTarget) -> Bool {
        switch target {
        case .uncommitted: true
        case .baseBranch(let branch): CodexShown.isClean(branch, maxLength: maxBranchLength) && !branch.hasPrefix("-")
            && !branch.contains(where: \.isWhitespace)
        case .commit(let sha): commitLengths.contains(sha.utf8.count) && sha.utf8.allSatisfy(\.isHexDigit)
        case .custom(let text): text.utf8.count <= maxReviewBytes && text.contains { !$0.isWhitespace }
        case .unknown: false
        }
    }

    /// `thread/start` in the same process, with the policy of the mode and the folder's
    /// trust as at the start. Its reply is judged like the first thread's (`threadLoaded`):
    /// `ready` names the new conversation. A thread that came back with another sandbox than
    /// was asked for ends the session. The old thread's background terminals are stopped
    /// first: nothing would list or stop them once the session is on another thread.
    private func newConversation() async throws(AgentFailure) -> CommandOutput {
        try await betweenTurns { () async throws(AgentFailure) -> CommandOutput in
            let previous = thread
            await cleanTerminals(of: previous)
            resumedThread = nil
            threadFailure = nil
            _ = try await request(.threadStart(threadParams))
            if let threadFailure {
                fail(threadFailure)
                throw threadFailure
            }
            guard thread != previous else { throw .refused("unreadable thread") }
            turnOf.removeAll()
            queued = [:]
            return .done
        }
    }

    /// `thread/revert`: the conversation loses the turn of `itemId` and every later one.
    /// Codex changes no file for it, and the answer says so.
    private func rewind(to itemId: String) async throws(AgentFailure) -> CommandOutput {
        let turn = try turn(of: itemId)
        _ = try await betweenTurns { () async throws(AgentFailure) -> JSONValue in
            try await request(.threadRevert(id: thread, beforeTurnId: turn))
        }
        return .text(Self.rewoundText)
    }

    /// `thread/fork`, through the turn of `itemId` or of the whole thread. The new thread is
    /// loaded read-only here and never driven: the engine resumes it in a session of its own.
    private func fork(at itemId: String?) async throws(AgentFailure) -> CommandOutput {
        let turn = try itemId.map { id throws(AgentFailure) in try self.turn(of: id) }
        let reply = try await betweenTurns { () async throws(AgentFailure) -> JSONValue in
            try await request(.threadFork(id: thread, lastTurnId: turn))
        }
        guard let forked = CodexReplies.forked(reply, from: thread) else { throw .refused("unreadable thread") }
        return .forked(conversationId: forked)
    }

    /// Stops the terminals `thread` left running. A failure is counted and does not stop the
    /// new conversation.
    private func cleanTerminals(of thread: String) async {
        guard case .result = await call(.backgroundTerminalsClean(threadId: thread)) else { return count("background-unclean") }
        guard !background.isEmpty else { return }
        background = []
        publish([.background([])])
    }

    /// The turn a row belongs to. An id the session saw no row for is taken as a turn's own
    /// id: Codex refuses one it does not know.
    private func turn(of itemId: String) throws(AgentFailure) -> String {
        if let turn = turnOf.value(itemId) { return turn }
        return try Self.itemId(itemId)
    }

    static func itemId(_ id: String) throws(AgentFailure) -> String {
        guard CodexEventMapper.isItemId(id) else { throw .refused("id") }
        return id
    }

    // MARK: MCP

    /// `mcpServerStatus/list`: the servers as the mapper keeps them, told as `mcp` when they
    /// changed. An answer without a list is refused and changes nothing. Only the first
    /// page is read: when Codex names a next one, the servers known before and not on this
    /// page are kept, and it is counted.
    @discardableResult
    func listServers() async throws(AgentFailure) -> [McpServerInfo] {
        let reply = try await request(.mcpServerStatusList)
        let listed = try readable(WireField.array(reply, "data"))
        let more = WireField.value(reply, "nextCursor") != nil
        if more { count("mcp-more-pages") }
        publish(mapper.serversListed(listed, partial: more))
        return mapper.servers
    }

    /// Codex reconnects no single server: `config/mcpServer/reload` reloads them all.
    private func reloadServers(asking server: String) async throws(AgentFailure) -> CommandOutput {
        _ = try serverName(server)
        _ = try await request(.mcpServerReload)
        return .mcp(try await listServers())
    }

    /// `mcpServer/oauth/login`: the URL the laptop opens. Only an `https` address is handed on.
    private func signIn(to server: String) async throws(AgentFailure) -> CommandOutput {
        let reply = try await request(.mcpServerOauthLogin(name: try serverName(server), threadId: thread))
        guard let url = CodexReplies.url(WireField.string(reply, "authorizationUrl")) else { throw .refused("login url") }
        return .openURL(url)
    }

    /// A server Codex named, by the name it gave: never a name only the client knows.
    private func serverName(_ name: String) throws(AgentFailure) -> String {
        guard CodexEventMapper.isServerName(name) else { throw .refused("server name") }
        guard mapper.servers.contains(where: { $0.name == name }) else { throw .refused("unknown server") }
        return name
    }

    // MARK: Usage, status, goal

    /// `account/rateLimits/read`: told as `limits`, and shown as a table. An answer without
    /// a snapshot, or with one that names no window and no reached limit, is refused.
    private func usage() async throws(AgentFailure) -> CommandOutput {
        let reply = try await request(.accountRateLimitsRead)
        guard case .object? = reply["rateLimits"] else { throw unreadable() }
        let events = mapper.limitsReported(reply["rateLimits"], at: clock())
        publish(events)
        var limits: AgentLimits?
        for case .limits(let reported) in events { limits = reported }
        return CodexReplies.usage(try readable(limits))
    }

    /// What the session runs with. The plan is read from `account/read` and left out when
    /// that fails; nothing else of the account is shown.
    private func status() async -> CommandOutput {
        var rows = [["Conversation", thread], ["Mode", mode.rawValue]]
        if let model { rows.append(["Model", model]) }
        if let effort { rows.append(["Effort", effort]) }
        rows.append(["Folder", trusted ? "trusted" : "read-only: Codex does not trust this folder"])
        switch await call(.accountRead) {
        case .result(let account): rows += CodexReplies.plan(account).map { [["Plan", $0]] } ?? []
        case .error, .failed: count("status-unread")
        }
        return CodexReplies.table("Status", rows)
    }

    /// No text shows the goal, blank text clears it, any other text sets it.
    private func goal(_ objective: String?) async throws(AgentFailure) -> CommandOutput {
        guard let objective else { return try readable(CodexReplies.goal(try await request(.goalGet(threadId: thread)))) }
        guard objective.contains(where: { !$0.isWhitespace }) else {
            _ = try await request(.goalClear(threadId: thread))
            return .done
        }
        guard objective.utf8.count <= CodexReplies.maxGoalBytes else { throw .refused("goal size") }
        _ = try await request(.goalSet(threadId: thread, objective))
        return .done
    }

    // MARK: Background terminals

    private func stopTerminal(_ id: String) async throws(AgentFailure) -> CommandOutput {
        let reply = try await request(.backgroundTerminalsTerminate(threadId: thread, id: try Self.itemId(id)))
        await reread(.background)
        guard WireField.bool(reply, "terminated") == true else { throw .refused("not running") }
        return .done
    }

    /// `thread/backgroundTerminals/list`, told as `background` when it changed. Each terminal
    /// is dated when the host first saw it listed, and keeps that date while it is listed. A
    /// read that fails or cannot be read throws, and what was told before stays.
    func refreshBackground() async throws(AgentFailure) {
        let read = try readable(CodexReplies.background(try await request(.backgroundTerminalsList(threadId: thread))))
        let now = clock()
        // Its ids are unique (`CodexReplies.background`); the first would win if not.
        let known = background.reduce(into: [String: Date]()) { dates, task in dates[task.id] = dates[task.id] ?? task.startedAt }
        let listed = read.map { $0.with(startedAt: known[$0.id] ?? now) }
        guard listed != background else { return }
        background = listed
        publish([.background(listed)])
    }

    // MARK: Search

    /// `fuzzyFileSearch` under the working directory. A query without text finds nothing and
    /// asks nothing.
    public func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] {
        try requireRunning()
        guard query.utf8.count <= CodexReplies.maxQueryBytes else { throw .refused("query size") }
        guard query.contains(where: { !$0.isWhitespace }) else { return [] }
        return try readable(CodexReplies.files(try await request(.fuzzyFileSearch(query: query, roots: [cwd])), cwd: cwd))
    }

    // MARK: Keeping the lists current

    /// Reads one of the session's lists again, in its own task. While one read of a kind
    /// runs, a second request for it is remembered and run once after it: a stream of
    /// notifications never starts more than one read at a time. Nothing is read once the
    /// session ended or `stop()` began.
    func follow(_ kind: FollowUp) {
        guard failure == nil, !isDraining, phase == .starting || phase == .running else { return }
        // During the handshake it is only remembered: `followWhatChanged` runs it after.
        guard phase == .running, following.insert(kind).inserted else {
            stale.insert(kind)
            return
        }
        Task { await self.rereadWhileStale(kind) }
    }

    /// Runs the re-reads that were asked for while the handshake ran.
    func followWhatChanged() {
        let waiting = stale
        stale = []
        for kind in waiting { follow(kind) }
    }

    private func rereadWhileStale(_ kind: FollowUp) async {
        repeat {
            stale.remove(kind)
            await reread(kind)
        } while stale.contains(kind) && phase == .running
        following.remove(kind)
    }

    /// One read of a list. When it fails or cannot be read, what was known stays, and it is
    /// counted: the next change notice or command reads again.
    func reread(_ kind: FollowUp) async {
        do {
            switch kind {
            case .background: try await refreshBackground()
            case .servers: try await listServers()
            case .skills: try await rereadSkills()
            }
        } catch {
            count("reread-failed")
        }
    }

    /// `skills/list` again; the catalog is told again when its commands changed. An answer
    /// without a list is refused and the skills stay as they were.
    func rereadSkills() async throws(AgentFailure) {
        let listed = try readable(CodexCatalog.skills(try await request(.skillsList(cwd: cwd))))
        skills = Self.table(of: listed)
        let updated = catalog.map { CodexCatalog.replacing(skills: listed, in: $0) }
        guard let updated, updated != catalog else { return }
        catalog = updated
        publish([.catalog(updated)])
    }

    static func table(of skills: [CodexCatalog.Skill]) -> [String: CodexCatalog.Skill] {
        skills.reduce(into: [:]) { $0[$1.name] = $1 }
    }

    // MARK: What the session notes of its events

    /// Remembers the turn a row belongs to, and that a command ran in the turn.
    func noted(_ item: TimelineItem) {
        guard let turn = mapper.activeTurnId else { return }
        turnOf.set(item.id, turn)
        if case .toolCall(let call) = item.kind, call.name == CodexEventMapper.shellTool { turnRanCommand = true }
    }

    /// A turn ended: when it ran a command, or terminals were known to run, the background
    /// terminals are read again. Queued messages Codex did not take in the turns it had for
    /// them are forgotten.
    func turnFinished() {
        queued = queued.compactMapValues { $0.turnsLeft > 1 ? QueuedEntry(id: $0.id, client: $0.client, turnsLeft: $0.turnsLeft - 1) : nil }
        guard turnRanCommand || !background.isEmpty else { return }
        turnRanCommand = false
        follow(.background)
    }

    /// Codex took a message into a turn. When it came from the thread's queue, the turn it
    /// started is the user's.
    ///
    /// Second line: when the mode's policy is no longer the one Codex last got, that turn
    /// runs under the old one. It is interrupted, unless `stopIfUnderOldPolicy` already did
    /// when it started, and the user is told. The message is in Codex's thread by now, so
    /// it is not reported as dropped: sending it again would send it twice.
    func delivered(_ clientId: UUID) {
        guard queued.removeValue(forKey: clientId.uuidString.lowercased()) != nil else { return }
        turnIsOurs = true
        // A fold interrupts nothing: the turn it reads may be long over (`holdToPolicy`).
        guard appliedPolicy != currentPolicy, !restoring.folding, let turn = mapper.activeTurnId else { return }
        Task { await self.stop(turn, saying: Self.queuedUnderOldMode) }
    }

    /// A turn began that the session did not start (the agent's own, or one Codex started
    /// from its queue) while the mode's policy is not the one Codex last got: it would run
    /// under the old one. It is interrupted at once, from a task of its own. A turn the
    /// session started carries its policy and is never stopped here.
    func stopIfUnderOldPolicy(_ turn: String) {
        guard !turnIsOurs, appliedPolicy != currentPolicy, !restoring.folding else { return }
        // With messages in the queue, `delivered` says which one was stopped.
        let said = queued.isEmpty ? Self.startedUnderOldMode : nil
        Task { await self.stop(turn, saying: said) }
    }

    /// Writes `turn/interrupt` for `turn` once, and tells the user why, once.
    private func stop(_ turn: String, saying text: String?) async {
        if let text { publish([.notice(.warning(text))]) }
        guard stoppedTurn != turn else { return }
        stoppedTurn = turn
        count("old-policy-turn-interrupted")
        _ = await call(.turnInterrupt(threadId: thread, turnId: turn))
    }

    /// Takes every waiting message back from the thread's queue (`thread/queue/delete`) and
    /// reports each as dropped, so the user can send it again under the mode that holds
    /// now. An entry Codex does not confirm as deleted is kept and counted: when its turn
    /// starts, it is stopped (`stopIfUnderOldPolicy`). One delete is waited for per entry,
    /// each with the session's request deadline.
    func takeBackQueue() async {
        for (key, entry) in queued {
            guard case .result(let reply) = await call(.queueDelete(threadId: thread, id: entry.id)),
                  WireField.bool(reply, "deleted") == true
            else {
                count("queue-not-taken-back")
                continue
            }
            queued[key] = nil
            publish([.inputState(clientId: entry.client, .dropped)])
        }
    }

    /// `thread/compacted`: a compaction the user asked for is over. If it ran without a
    /// turn of its own, the next turn is not marked as the user's because of it.
    func compactionReported() {
        guard awaitingCompaction else { return }
        awaitingCompaction = false
        awaitingOwnTurn = false
    }
}

private extension UInt8 {
    var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}
