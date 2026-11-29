import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension ServiceHarness {
    var board: BoardStore { BoardStore(store: store) }

    /// Opens the board for a new recorder and returns it with the replies.
    func openBoard() async -> (OutboxRecorder, [ServerMessage]) {
        let recorder = OutboxRecorder()
        let replies = await service.handle(.openBoard, client: recorder.outbox)
        return (recorder, replies)
    }

    /// A goal of this project with `steps` steps, saved as the user would.
    func goal(_ title: String = "Ship the board", steps: Int = 2, project: String? = nil) throws -> GoalWithSteps {
        let draft = PlanDraft(
            goalId: nil, goalTitle: title, projectPath: project ?? path,
            steps: (0..<steps).map { DraftStep(title: "Step \($0 + 1)", workflow: .implement, dependsOn: $0 == 0 ? [] : [$0 - 1]) },
            baseRevision: nil)
        return try board.save(draft, id: UUID(), at: clock.now)
    }
}

extension ServerMessage {
    var goalValue: GoalWithSteps? {
        if case .goalUpdated(let goal) = self { return goal }
        return nil
    }
}

/// A5: the board on the wire. The user's own edits need no proposal; every client that opened
/// the board gets every change, with the host's derived status.
@Suite struct SupervisorBoardServiceTests {
    @Test(.timeLimit(.minutes(1))) func openingTheBoardSendsItWithDerivedStatus() async throws {
        try await withService { h in
            let plan = try h.goal()
            try h.board.link(step: plan.steps[0].id, sessionId: "s-1")
            try h.store.upsert(SessionInfo(id: "s-1", name: "w", projectPath: h.path, status: .working, lastActivity: h.clock.now, task: nil))
            let (recorder, replies) = await h.openBoard()
            defer { recorder.stop() }
            #expect(replies.isEmpty)
            #expect(await recorder.waitFor { !$0.isEmpty })
            guard case .boardState(let goals)? = recorder.messages.first else { Issue.record("\(recorder.messages)"); return }
            #expect(goals.map(\.goal.id) == [plan.goal.id])
            #expect(goals[0].steps.map(\.derived) == [.running, nil])
            #expect(await h.service.boardGoals(projectPath: h.path).map(\.goal.id) == [plan.goal.id])
            #expect(await h.service.boardGoals(projectPath: "/elsewhere").isEmpty)
            #expect(await h.service.boardGoals(projectPath: nil).count == 1)
            #expect(await h.service.handle(.openBoard, client: nil) == [.error("no client channel")])
        }
    }

    @Test(.timeLimit(.minutes(1))) func everySubscriberGetsAGoalUpdate() async throws {
        try await withService { h in
            let plan = try h.goal()
            let (first, _) = await h.openBoard()
            let (second, _) = await h.openBoard()
            defer { first.stop(); second.stop() }
            #expect(await h.service.handle(.setStep(id: plan.steps[1].id, status: .done), client: first.outbox) == [])
            for recorder in [first, second] {
                #expect(await recorder.waitFor { $0.compactMap(\.goalValue).last?.steps[1].manual == .done })
            }
            #expect(await h.service.handle(.followGoal(id: plan.goal.id, on: true), client: nil) == [])
            #expect(await second.waitFor { $0.compactMap(\.goalValue).last?.goal.follows == true })
            #expect(await h.service.handle(.removeGoal(id: plan.goal.id), client: nil) == [])
            #expect(await first.waitFor { $0.last == .goalRemoved(plan.goal.id) })
            // A closed board gets nothing more.
            #expect(await h.service.handle(.closeBoard, client: second.outbox) == [])
            let other = try h.goal("Another")
            #expect(await h.service.handle(.followGoal(id: other.goal.id, on: true), client: nil) == [])
            #expect(await first.waitFor { $0.compactMap(\.goalValue).last?.goal.id == other.goal.id })
            #expect(!second.messages.compactMap(\.goalValue).contains { $0.goal.id == other.goal.id })
        }
    }

    @Test(.timeLimit(.minutes(1))) func theUsersGoalIsCreatedRenamedAndClosedWithoutAProposal() async throws {
        try await withService { h in
            let id = UUID()
            let goal = Goal(id: id, title: "Cut cold start", projectPath: h.path, status: .active, follows: false, createdAt: h.clock.now)
            #expect(await h.service.handle(.saveGoal(goal), client: nil) == [])
            var saved = try #require(try h.board.board().first)
            #expect(saved.goal.id == id && saved.goal.title == "Cut cold start" && saved.steps.isEmpty)

            let paused = Goal(id: UUID(), title: "Later", projectPath: nil, status: .paused, follows: true, createdAt: h.clock.now)
            #expect(await h.service.handle(.saveGoal(paused), client: nil) == [])
            let later = try #require(try h.board.board().first { $0.goal.id == paused.id })
            #expect(later.goal.status == .paused && later.goal.follows)

            // A rename keeps the steps; it is made against the revision the client saw.
            let plan = try h.goal("With steps")
            let renamed = Goal(id: plan.goal.id, title: "Renamed", projectPath: h.path, status: .done, follows: true,
                               createdAt: h.clock.now, revision: plan.goal.revision)
            #expect(await h.service.handle(.saveGoal(renamed), client: nil) == [])
            saved = try #require(try h.board.board().first { $0.goal.id == plan.goal.id })
            #expect(saved.goal.title == "Renamed" && saved.goal.status == .done && saved.goal.follows)
            #expect(saved.steps.map(\.id) == plan.steps.map(\.id))
            #expect(saved.steps[1].dependsOn == [plan.steps[0].id])
            // Status only: no new revision needed.
            let reopened = Goal(id: plan.goal.id, title: "Renamed", projectPath: h.path, status: .active, follows: true,
                                createdAt: h.clock.now, revision: 0)
            #expect(await h.service.handle(.saveGoal(reopened), client: nil) == [])
            // A title made against an old revision is refused.
            let stale = Goal(id: plan.goal.id, title: "Old view", projectPath: h.path, status: .active, follows: true,
                             createdAt: h.clock.now, revision: plan.goal.revision)
            #expect(await h.service.handle(.saveGoal(stale), client: nil) == [.error("the goal changed since you last saw it")])
        }
    }

    @Test(.timeLimit(.minutes(1))) func editsThatDoNotHoldAreRefused() async throws {
        try await withService { h in
            let plan = try h.goal()
            let moved = Goal(id: plan.goal.id, title: "Moved", projectPath: nil, status: .active, follows: false, createdAt: h.clock.now)
            #expect(await h.service.handle(.saveGoal(moved), client: nil) == [.error("unknown goal")])
            let foreign = Goal(id: UUID(), title: "x", projectPath: "/nope", status: .active, follows: false, createdAt: h.clock.now)
            #expect(await h.service.handle(.saveGoal(foreign), client: nil) == [.error(HostErrorText.unknownProject)])
            let empty = Goal(id: UUID(), title: "", projectPath: nil, status: .active, follows: false, createdAt: h.clock.now)
            #expect(await h.service.handle(.saveGoal(empty), client: nil) == [.error(SupervisorService.badGoal)])
            #expect(await h.service.handle(.setStep(id: UUID(), status: .done), client: nil) == [.error("unknown step")])
            #expect(await h.service.handle(.removeGoal(id: UUID()), client: nil) == [.error("unknown goal")])
            #expect(await h.service.handle(.followGoal(id: UUID(), on: true), client: nil) == [.error("unknown goal")])
            for failure in [BoardStore.Failure.full, .tooLong, .cycle, .empty] {
                #expect(!SupervisorService.message(for: failure).isEmpty)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aBoardThatCannotBeReadIsAStoreFailure() async throws {
        try await withService { h in
            let plan = try h.goal()
            let (recorder, _) = await h.openBoard()
            defer { recorder.stop() }
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.openBoard().1 == [.error(HostErrorText.storeFailure)])
            #expect(await h.service.boardGoals(projectPath: nil).isEmpty)
            // The change is made; the goal cannot be read back to push it (logged).
            #expect(await h.service.handle(.followGoal(id: plan.goal.id, on: true), client: nil) == [])
            #expect(recorder.messages.compactMap(\.goalValue).isEmpty)
            try h.trigger("goals_broken", "BEFORE UPDATE ON supervisor_goals")
            #expect(await h.service.handle(.followGoal(id: plan.goal.id, on: false), client: nil) == [.error(HostErrorText.storeFailure)])
            #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot read a changed goal") })
        }
    }

    @Test(.timeLimit(.minutes(1))) func aRunReadsTheBoardThroughItsTool() async throws {
        try await withService { h in
            _ = try h.goal("Readable goal")
            let read = SupervisorProposalFlowTests.use("read_board", .object([:]))
            h.http.enqueue(.reply(Responses.message([read], stop: "tool_use")), .reply(Responses.text("Read it.")))
            #expect(await h.sendGlobal("What is on the board?") == [])
            await h.service.waitForRuns()
            #expect(h.http.requests.count == 2)
            #expect(h.http.requests.last?.text.contains("Readable goal") == true)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aBoardOnlyClientGetsNoProjectStateOrBudget() async throws {
        try await withService { h in
            let (board, _) = await h.openBoard()
            defer { board.stop() }
            await h.service.pushChangedFeeds()
            try h.prefill(5)
            await h.service.broadcastBudget()
            let plan = try h.goal()
            #expect(await h.service.handle(.followGoal(id: plan.goal.id, on: true), client: nil) == [])
            #expect(await board.waitFor { $0.contains { $0.goalValue != nil } })
            #expect(!board.messages.contains { $0.projectStateValue != nil || $0.budgetValue != nil })
        }
    }

    @Test(.timeLimit(.minutes(1))) func closingOrReopeningAGoalRaisesItsRevision() async throws {
        try await withService { h in
            let plan = try h.goal()
            try h.board.setGoal(plan.goal.id, status: .done, follows: nil)
            #expect(try h.board.board()[0].goal.revision == plan.goal.revision + 1)
            try h.board.setGoal(plan.goal.id, status: .done, follows: true)
            #expect(try h.board.board()[0].goal.revision == plan.goal.revision + 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aBoardClientWhoseChannelIsFullIsDropped() async throws {
        try await withService { h in
            _ = try h.goal()
            let full = ClientOutbox(buffer: 0)
            #expect(await h.service.handle(.openBoard, client: full) == [])
            #expect(await h.service.subscribers[SupervisorService.boardKey]?[full.id] == nil)
        }
    }
}
