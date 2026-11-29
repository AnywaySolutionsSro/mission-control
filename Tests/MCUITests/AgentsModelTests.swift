import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// U11: the Agents view's rows. Built from the conversation's subagent calls and the
/// session's background tasks; nesting counts steps; states follow the events; every text is
/// sanitized and bounded; stops show their outcome, a refusal included.
@MainActor
struct AgentsModelTests {
    typealias F = AgentsFixtures
    let sent = SentMessages()

    // MARK: Rows from events

    @Test func rowsListTheMainAgentThenSubagentsThenBackgroundTasks() {
        let model = F.model(sent: sent)
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows.map(\.id) == ["main", "call:t1", "call:t2", "task:bk2wftbu9"])
        #expect(rows.map(\.kind) == [.main, .subagent, .subagent, .task(.shell)])
        #expect(rows.map(\.title) == [
            "Ship the gallery grid", "Find every grid breakpoint", "Check the layout on small screens", "npm run dev",
        ])
        #expect(rows.map(\.state) == [.running, .done, .running, .running])
        #expect(rows.map(\.kindLabel) == ["Main agent", "Subagent", "Subagent", "Background shell"])
    }

    @Test func aSubagentCountsTheStepsNestedUnderItAndKnowsWhenItStarted() {
        let model = F.model(sent: sent)
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows[1].steps == 2)
        #expect(rows[2].steps == 1)
        #expect(rows[1].startedAt == Fixtures.ago(180))
        // A finished one ran as long as its result says; a running one until now.
        #expect(rows[1].elapsed == 42)
        #expect(rows[2].elapsed == 90)
        #expect(rows[1].opening == .capsule(stripId: "t1", itemId: "t1"))
        #expect(rows[0].opening == .latest && rows[0].startedAt == nil && rows[0].elapsed == nil)
    }

    @Test func onlyTopLevelTaskAndAgentCallsAreSubagents() {
        let items = [
            F.task("t1", "One"), F.task("c1", "spawnAgent: Two", name: "Agent"),
            TimelineItem(id: "b1", at: Fixtures.now, kind: .toolCall(ToolCall(
                toolUseId: "tu-b1", name: "Bash", summary: "ls", status: .running))),
            // A subagent started by a subagent is its parent's step, not a row.
            TimelineItem(id: "t9", at: Fixtures.now, kind: .toolCall(ToolCall(
                toolUseId: "tu-t9", name: "Task", summary: "Nested", status: .running, parentToolUseId: "tu-t1"))),
        ]
        let model = F.model(items: items, sent: sent)
        #expect(model.agentRows(for: F.claudeId).map(\.id) == ["main", "call:t1", "call:c1", "task:bk2wftbu9"])
        #expect(model.runningAgents(in: F.claudeId) == 3)
    }

    @Test func theStoreRemembersOnlyTheNewestSubagentCalls() {
        let items = (0..<70).map { F.task("t\($0)", "Agent \($0)", status: .succeeded) }
        let model = F.model(items: items, sent: sent)
        let calls = model.timelines[F.claudeId]?.agentCalls ?? []
        #expect(calls.count == TimelineStore.Limits.agentCalls)
        #expect(calls.first?.itemId == "t6")
        #expect(model.timelines[F.claudeId]?.runningAgentCalls == 0)
    }

    @Test func subagentStatesFollowTheirCalls() {
        let model = F.model(sent: sent)
        model.apply(.timeline(sessionId: F.claudeId, items: [
            F.task("t2", "Check the layout on small screens", status: .failed, age: 90, durationMs: 3_000),
        ], reset: false))
        let row = model.agentRows(for: F.claudeId)[2]
        #expect(row.state == .failed && row.stateLabel == "Failed")
        #expect(row.elapsed == 3)
        #expect(row.stop == nil)
        // A later update of a call already seen keeps when it started.
        #expect(row.startedAt == Fixtures.ago(90))
    }

    @Test func theMainAgentsStateFollowsTheSession() {
        let cases: [(SessionStatus, [BackgroundTaskInfo]?, AgentRow.State, String)] = [
            (.working, nil, .running, "Running"),
            (.waitingOnMe, nil, .needsYou, "Waiting for you"),
            (.idle, [F.shell], .waiting(shells: 1), "Waiting on 1 shell"),
            (.idle, [F.shell, F.watcher, F.reviewer], .waiting(shells: 2), "Waiting on 2 shells"),
            (.idle, [F.reviewer], .idle, "Idle"),
            (.unknown, nil, .idle, "Idle"),
            (.done, nil, .done, "Done"),
            (.errored, nil, .failed, "Failed"),
            (.interrupted, nil, .stopped, "Stopped"),
        ]
        for (status, tasks, state, label) in cases {
            let model = F.model(sessions: [F.session(status: status, tasks: tasks)], sent: sent)
            let main = model.agentRows(for: F.claudeId)[0]
            #expect(main.state == state && main.stateLabel == label)
        }
    }

    @Test func aSubagentWithoutASummaryIsNamedByItsTool() {
        let model = F.model(items: [F.task("t1", "")], sent: sent)
        #expect(model.agentRows(for: F.claudeId)[1].title == "Task")
    }

    @Test func aSessionNotShownHasNoConversationToReadSubagentsFrom() {
        let model = F.model(sessions: [F.session(tasks: [F.shell]), F.session("s-other", tasks: [F.watcher])], sent: sent)
        #expect(model.agentRows(for: "s-other").map(\.id) == ["main", "task:b7"])
    }

    @Test func aSessionWithoutATaskIsNamedByItsName() {
        let bare = Fixtures.session(F.claudeId, project: "atelier", status: .idle, age: 30, task: nil)
        let model = F.model(sessions: [bare], sent: sent)
        #expect(model.agentRows(for: F.claudeId)[0].title == SessionRowModel(bare).name)
        #expect(model.agentRows(for: "s-gone").isEmpty)
    }

    // MARK: Background tasks

    @Test func aTaskNoLongerListedIsDoneAndOneListedAgainRuns() {
        let clock = TestClock()
        let model = F.model(sent: sent, clock: clock)
        clock.advance(30)
        model.apply(.event(seq: 2, .sessionUpdated(F.session(tasks: []))))
        let ended = model.agentRows(for: F.claudeId)[3]
        #expect(ended.state == .done && ended.elapsed == 30 && ended.stop == nil)
        #expect(model.runningAgents(in: F.claudeId) == 1)
        model.apply(.event(seq: 3, .sessionUpdated(F.session(tasks: [F.shell]))))
        #expect(model.agentRows(for: F.claudeId)[3].state == .running)
        #expect(model.agentRows(for: F.claudeId)[3].startedAt == Fixtures.now)
    }

    @Test func tasksWithUnusableIdsAreLeftOutAndDuplicatesShownOnce() {
        let hostile = [
            BackgroundTaskInfo(id: "", kind: .shell, summary: "empty id"),
            BackgroundTaskInfo(id: String(repeating: "x", count: 129), kind: .shell, summary: "too long"),
            F.shell, F.shell,
            BackgroundTaskInfo(id: "u1", kind: .unknown, summary: "from a newer host"),
        ]
        let model = F.model(sessions: [F.session(tasks: hostile)], sent: sent)
        let tasks = model.agentRows(for: F.claudeId).filter { $0.kind != .main && $0.kind != .subagent }
        #expect(tasks.map(\.id) == ["task:bk2wftbu9", "task:u1"])
        #expect(tasks[1].kindLabel == "Background task")
        #expect(AgentsViewState.listed([BackgroundTaskInfo(id: String(repeating: "y", count: 128), kind: .agent, summary: "")]).count == 1)
    }

    @Test func finishedTasksAreBoundedAndRunningOnesAlwaysStay() {
        let clock = TestClock()
        let first = (0..<64).map { BackgroundTaskInfo(id: "a\($0)", kind: .shell, summary: "first \($0)") }
        let model = F.model(sessions: [F.session(tasks: first)], sent: sent, clock: clock)
        let second = (0..<64).map { BackgroundTaskInfo(id: "b\($0)", kind: .agent, summary: "second \($0)") }
        clock.advance(1)
        model.apply(.event(seq: 2, .sessionUpdated(F.session(tasks: second))))
        let tasks = model.agentsView.tasks[F.claudeId] ?? []
        #expect(tasks.count == 64)
        #expect(tasks.allSatisfy { $0.isLive })
        #expect(tasks.first?.id == "b0")
    }

    @Test func aSessionThatGoesTakesItsRecordsAndTheOpenView() {
        let model = F.model(sessions: [F.session(tasks: [F.shell]), F.session("s-other", tasks: [F.watcher])], sent: sent)
        #expect(model.toggleAgents())
        model.apply(.event(seq: 2, .sessionRemoved(id: F.claudeId)))
        #expect(model.agentsView.tasks[F.claudeId] == nil)
        #expect(model.agentsView.tasks["s-other"]?.count == 1)
        #expect(model.agentsView.open == nil)
    }

    @Test func onlyClaudeReadsATasksOutputBack() {
        let codex = F.model(sessions: [F.session(F.codexId, tasks: [F.shell], agent: .codex)], shown: F.codexId, items: [], sent: sent)
        #expect(codex.agentRows(for: F.codexId)[1].opening == .none)
        let claude = F.model(sent: sent)
        #expect(claude.agentRows(for: F.claudeId)[3].opening == .output(taskId: "bk2wftbu9"))
    }

    // MARK: Safe text

    @Test func hostileTitlesAreSanitizedAndBounded() {
        let hiddenSet = "\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{2060}\u{FEFF}\u{061C}\u{00AD}\u{7F}\u{85}\u{9B}"
            + "\u{202A}\u{202B}\u{202D}\u{2066}\u{2067}\u{2068}\u{2069}"
        let title = "\u{1B}[31mrm -rf /\u{1B}[0m \u{202E}gnp.exe\u{202C}\nnext line" + hiddenSet + String(repeating: "é", count: 400)
        let task = BackgroundTaskInfo(id: "h1", kind: .agent, summary: "\u{07}beep\u{200B}" + title)
        let model = F.model(
            sessions: [F.session(tasks: [task])], items: [F.task("t1", title)], sent: sent)
        let rows = model.agentRows(for: F.claudeId)
        // Controls, DEL and C1, bidi embeddings, overrides, isolates and marks, zero-width and
        // other hidden characters: none survive.
        let hidden: Set<UInt32> = Set([0x7F, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2060, 0xFEFF, 0x061C, 0x00AD])
            .union(0x00...0x1F).union(0x80...0x9F).union(0x202A...0x202E).union(0x2066...0x2069)
        for row in rows {
            #expect(!row.title.unicodeScalars.contains { hidden.contains($0.value) }, "\(row.id)")
            #expect(row.title.count <= AgentRow.titleLimit + 1)
        }
        #expect(rows[1].title.hasPrefix("rm -rf /"))
    }

    @Test func durationsReadAsTheTerminalWouldSayThem() {
        #expect(AgentRow.duration(4) == "4 s")
        #expect(AgentRow.duration(200) == "3 min 20 s")
        #expect(AgentRow.duration(3_900) == "1 h 5 min")
        #expect(AgentRow.duration(-5) == "0 s")
        #expect(AgentRow.duration(.nan) == "0 s")
        #expect(AgentRow.duration(.infinity) == "0 s")
        #expect(AgentRow.duration(1e300) == "100000 h 0 min")
    }

    // MARK: Stops

    @Test func aStopShowsStoppingThenStoppedWhenTheHostSaysDone() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask("bk2wftbu9", sessionId: F.claudeId)
        #expect(sent.commands == [.stopTask(id: "bk2wftbu9")])
        var row = model.agentRows(for: F.claudeId)[3]
        #expect(row.stopNote == .stopping && row.noteText == "Stopping…" && row.stop == nil)
        model.apply(.commandOutput(sessionId: F.claudeId, command: .stopTask, output: .done))
        model.apply(.event(seq: 2, .sessionUpdated(F.session(tasks: []))))
        row = model.agentRows(for: F.claudeId)[3]
        #expect(row.state == .stopped && row.stateLabel == "Stopped" && row.stopNote == nil)
    }

    @Test func aTaskThatEndsWhileItsStopWaitsCountsAsStopped() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask("bk2wftbu9", sessionId: F.claudeId)
        model.apply(.event(seq: 2, .sessionUpdated(F.session(tasks: []))))
        #expect(model.agentsView.stops[F.claudeId] == [AgentStopRecord(taskId: "bk2wftbu9", outcome: .stopped)])
        #expect(model.agentRows(for: F.claudeId)[3].state == .stopped)
    }

    @Test func aRefusedStopIsShownWithItsReasonNeverHidden() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask("bk2wftbu9", sessionId: F.claudeId)
        let subject = HostErrorSubject(request: RequestName.runCommand, sessionId: F.claudeId, itemId: "stopTask")
        model.apply(.failure(HostError(.failed, message: "not running\u{1B}[0m", subject: subject)))
        let row = model.agentRows(for: F.claudeId)[3]
        #expect(row.state == .running)
        #expect(row.stopNote == .refused("not running"))
        #expect(row.noteText == "Didn't stop: not running")
        // It can be asked again.
        #expect(row.stop == .task("bk2wftbu9"))
    }

    @Test func anErrorForAnotherCommandOrSessionLeavesTheStopWaiting() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask("bk2wftbu9", sessionId: F.claudeId)
        model.apply(.failure(HostError(.failed, message: "x", subject: HostErrorSubject(
            request: RequestName.runCommand, sessionId: F.claudeId, itemId: "context"))))
        model.apply(.failure(HostError(.failed, message: "x", subject: HostErrorSubject(
            request: RequestName.runCommand, sessionId: "s-other", itemId: "stopTask"))))
        model.apply(.commandOutput(sessionId: F.claudeId, command: .context, output: .done))
        #expect(model.agentRows(for: F.claudeId)[3].stopNote == .stopping)
    }

    @Test func anOlderHostsErrorRefusesEveryStopStillWaiting() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask("bk2wftbu9", sessionId: F.claudeId)
        model.apply(.error("something failed"))
        #expect(model.agentRows(for: F.claudeId)[3].stopNote == .refused(AppModel.hostErrorMessage))
        // Nothing left waiting: a second one changes nothing.
        let before = model.agentsView
        model.apply(.error("again"))
        #expect(model.agentsView == before)
    }

    @Test func answersWithoutAStopWaitingChangeNothing() {
        let state = AgentsViewState()
        #expect(state.stopAnswered(in: F.claudeId, requestId: nil, refusal: nil) == state)
        #expect(state.moving(by: 1, in: []) == state)
        #expect(state.selectedIndex(in: []) == nil)
        #expect(state.selecting(0, in: []) == state)
    }

    /// Review: answers are matched to what is awaited, never to what the row shows. A list
    /// update that ends A changes A's row, not the queue: the done is A's, the refusal B's.
    @Test func twoStopsAListUpdateThenDoneThenARefusalLandsOnB() {
        let model = F.model(sessions: [F.session(tasks: [F.shell, F.watcher])], sent: sent)
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        model.stopBackgroundTask(F.watcher.id, sessionId: F.claudeId)
        model.apply(.event(seq: 2, .sessionUpdated(F.session(tasks: [F.watcher]))))
        #expect(model.agentsView.pending[F.claudeId]?.map(\.taskId) == [F.shell.id, F.watcher.id])
        model.apply(.commandOutput(sessionId: F.claudeId, command: .stopTask, output: .done))
        model.apply(.failure(HostError(.failed, message: "not running", subject: HostErrorSubject(
            request: RequestName.runCommand, sessionId: F.claudeId, itemId: "stopTask"))))
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows[3].state == .stopped)
        #expect(rows[4].state == .running && rows[4].stopNote == .refused("not running"))
        #expect(model.agentsView.pending[F.claudeId] == nil)
    }

    @Test func anAnswerThatNamesItsRequestSettlesThatStop() throws {
        let model = F.model(sessions: [F.session(tasks: [F.shell, F.watcher])], sent: sent)
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        model.stopBackgroundTask(F.watcher.id, sessionId: F.claudeId)
        let second = try #require(sent.commandRequests.last ?? nil)
        // An id this client never sent settles nothing.
        model.apply(.commandOutput(sessionId: F.claudeId, command: .stopTask, output: .done, requestId: UUID()))
        #expect(model.agentsView.pending[F.claudeId]?.count == 2)
        model.apply(.commandOutput(sessionId: F.claudeId, command: .stopTask, output: .done, requestId: second))
        #expect(model.agentsView.pending[F.claudeId]?.map(\.taskId) == [F.shell.id])
        #expect(model.agentsView.stops[F.claudeId]?.last == AgentStopRecord(taskId: F.watcher.id, outcome: .stopped))
        #expect(model.agentRows(for: F.claudeId)[3].stopNote == .stopping)
    }

    /// The Now card's Stop pressed twice sends one stop while the first is awaited.
    @Test func aSecondStopWhileOneIsAwaitedSendsNothing() {
        let model = F.model(sent: sent)
        let view = BackgroundWorkView(
            tasks: SessionRowModel(F.session(status: .idle, tasks: [F.shell])).backgroundTasks, agent: .claude,
            isExpanded: true, onToggle: {}, onStop: { model.stopBackgroundTask($0, sessionId: F.claudeId) })
        view.onStop?(F.shell.id)
        view.onStop?(F.shell.id)
        #expect(sent.commands == [.stopTask(id: F.shell.id)])
        model.apply(.commandOutput(sessionId: F.claudeId, command: .stopTask, output: .done))
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        #expect(sent.commands.count == 2)
    }

    /// Re-review: a stop never answered is given up when the link drops: the row says so
    /// and it can be stopped again.
    @Test func aDroppedLinkRefusesEveryStopStillAwaited() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        model.apply(.reconnecting(attempt: 1))
        var row = model.agentRows(for: F.claudeId)[3]
        #expect(row.stopNote == .refused(AppModel.offlineMessage))
        #expect(model.agentsView.pending[F.claudeId] == nil)
        model.apply(.connected)
        row = model.agentRows(for: F.claudeId)[3]
        #expect(row.stop == .task(F.shell.id))
        #expect(model.toggleAgents())
        model.agentsView.open?.selectedId = row.id
        #expect(model.handle(.character("x")))
        #expect(sent.commands == [.stopTask(id: F.shell.id), .stopTask(id: F.shell.id)])
    }

    /// Re-review: past `commandAnswerWindow` without an answer, a stop is refused; a newer
    /// one still waits. The Now card's Stop works again.
    @Test func aStopUnansweredPastTheWindowIsRefused() {
        let clock = TestClock()
        let model = F.model(sessions: [F.session(tasks: [F.shell, F.watcher])], sent: sent, clock: clock)
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        clock.advance(AppModel.commandAnswerWindow - 5)
        model.stopBackgroundTask(F.watcher.id, sessionId: F.claudeId)
        clock.advance(6)
        model.tick()
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows[3].stopNote == .refused(AppModel.noAnswerMessage))
        #expect(rows[4].stopNote == .stopping)
        #expect(model.agentsView.pending[F.claudeId]?.map(\.taskId) == [F.watcher.id])
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        #expect(sent.commands.count == 3)
    }

    @Test func awaitedStopsAreBounded() {
        var state = AgentsViewState()
        for index in 0..<70 {
            state = state.stopping("t\(index)", in: "s", requestId: UUID(), at: Fixtures.now)
        }
        #expect(state.pending["s"]?.count == BackgroundTaskInfo.maxTasks)
        #expect(state.pending["s"]?.first?.taskId == "t6")
    }

    @Test func aStopForATaskTheSessionNoLongerListsIsNotSent() {
        let model = F.model(sent: sent)
        model.stopBackgroundTask("gone", sessionId: F.claudeId)
        #expect(sent.commands.isEmpty)
        #expect(model.agentsView.stops[F.claudeId] == nil)
    }

    @Test func askingTwiceKeepsOneRecordPerTaskOnTheRow() {
        let state = AgentsViewState().stopping("a", in: "s", requestId: UUID(), at: Fixtures.now).stopping("a", in: "s", requestId: UUID(), at: Fixtures.now)
            .stopping("b", in: "s", requestId: UUID(), at: Fixtures.now)
        #expect(state.stops["s"]?.map(\.taskId) == ["a", "b"])
        #expect(state.pending["s"]?.map(\.taskId) == ["a", "a", "b"])
    }

    // MARK: Terminal

    /// I4: while the conversation is in a terminal nothing stops from here, the strip is
    /// hidden, and a stop is never sent.
    @Test func inATerminalNoRowHasAStopAndTheStripIsHidden() {
        let model = F.model(sent: sent)
        let session = F.session(tasks: [F.shell]).with(drive: .terminal)
        model.apply(.event(seq: 2, .sessionUpdated(session)))
        #expect(model.agentRows(for: F.claudeId).allSatisfy { $0.stop == nil })
        #expect(model.agentRows(for: F.claudeId).count == 4)
        #expect(model.runningAgents(in: F.claudeId) == 0)
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        #expect(sent.commands.isEmpty)
    }

    @Test func aRefusedInterruptSaysWhyInsteadOfThatItWasSent() {
        let model = F.model(sent: sent)
        model.interrupt(sessionId: F.claudeId)
        model.apply(.failure(HostError(.failed, message: "no turn is running\u{1B}[0m", subject: HostErrorSubject(
            request: RequestName.interrupt, sessionId: F.claudeId))))
        #expect(model.toast?.message == "Couldn't interrupt " + SessionRowModel(F.session()).name + ": no turn is running")
        model.apply(.failure(HostError(.failed, message: "gone", subject: HostErrorSubject(
            request: RequestName.interrupt, sessionId: "s-unknown"))))
        #expect(model.toast?.message == "Couldn't interrupt the session: gone")
    }
}
