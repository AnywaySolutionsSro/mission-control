import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A14 review: the user comes first. A message typed while a wake or a briefing decides wins,
/// with no race across the budget check; a refused message stops nothing; a briefing stays
/// within the day's scheduled ceiling and the put-away of either kind.
@Suite(.timeLimit(.minutes(1))) struct SupervisorUserFirstTests {
    @Test func aMessageTypedWhileABriefingDecidesWins() async throws {
        let keys = SuspendingKeys()
        let rig = try await BriefingRig(keys: keys)
        defer { rig.cleanup() }
        let tick = Task { await rig.service.briefingTick() }
        // The briefing waits in its budget check; the user types meanwhile.
        #expect(await eventually { keys.calls == 1 })
        let sent = Task { await rig.send("What now?") }
        #expect(await eventually { keys.calls == 2 })
        keys.release()
        #expect(await tick.value == nil)
        #expect(await sent.value == [])
        await rig.service.waitForRuns()
        #expect(rig.briefings.isEmpty)
        #expect(try rig.rows().isEmpty)
        let thread = try SupervisorStore(store: rig.store).thread(projectPath: rig.path)
        #expect(thread.map(\.role) == [.user, .supervisor] && thread.first?.body == "What now?")
        // Nothing was lost: the next tick briefs.
        #expect(await rig.tick() == .daily)
    }

    @Test func aMessageTypedWhileAWakeDecidesWins() async throws {
        let keys = SuspendingKeys()
        keys.release()
        let rig = try WakeRig(brain: ScriptedBrain(events: [.finished(text: WakeRig.answer, usage: .dollars(0))]), keys: keys)
        defer { rig.project.cleanup() }
        let plan = try rig.goal()
        await rig.tick()
        try rig.set(plan, .idle)
        // The wake waits in its budget read; the user types meanwhile.
        keys.hold()
        let start = keys.calls
        let tick = Task { await rig.service.followTick() }
        #expect(await eventually { keys.calls == start + 1 })
        let sent = Task { await rig.send("What now?") }
        #expect(await eventually { keys.calls == start + 2 })
        keys.release()
        await tick.value
        #expect(await sent.value == [])
        await rig.service.waitForRuns()
        #expect(rig.wakes.isEmpty)
        let thread = try SupervisorStore(store: rig.store).thread(projectPath: rig.path)
        #expect(thread.map(\.body) == ["What now?", WakeRig.answer])
    }

    @Test func aRefusedMessageDoesNotStopTheBriefing() async throws {
        let brain = HeldBrain()
        let rig = try await BriefingRig(brain: brain)
        defer { rig.cleanup() }
        #expect(await rig.service.briefingTick() == .daily)
        #expect(await eventually { rig.briefings.count == 1 })
        #expect(await rig.send(" ") == [.error("empty message")])
        #expect(await rig.send("Hi", path: "/not/listed") == [.error(HostErrorText.unknownProject)])
        // Past the hard stop the message is refused by the budget: the briefing still runs.
        try rig.spend(195)
        #expect(await rig.send("Hi").first?.errorText != nil)
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: nil)
        #expect(brain.cancelled.withLock { $0 }.isEmpty)
        #expect(await rig.service.briefingRun != nil)
        await rig.service.yieldBriefing()
        await rig.service.waitForRuns()
    }

    @Test func noBriefingStartsWhileTheUsersRunIsInFlightOrAfterTheClientLeft() async throws {
        let brain = HeldBrain(holding: [.global])
        let rig = try await BriefingRig(brain: brain)
        defer { rig.cleanup() }
        #expect(await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: nil) == [])
        #expect(await eventually { brain.turns.withLock { $0 }.count == 1 })
        #expect(await rig.service.briefingTick() == nil)
        await brain.cancel(thread: .global)
        await rig.service.waitForRuns()
        // The client leaves while the briefing waits in its budget check.
        let keys = SuspendingKeys()
        let gone = try await BriefingRig(keys: keys)
        defer { gone.cleanup() }
        let tick = Task { await gone.service.briefingTick() }
        #expect(await eventually { keys.calls == 1 })
        await gone.service.clientGone(gone.recorder.outbox.id)
        keys.release()
        #expect(await tick.value == nil)
        #expect(try gone.rows().isEmpty)
        // With the user's run over and a client back, it briefs.
        #expect(await rig.tick() == .daily)
    }

    @Test func aBriefingStaysWithinTheDaysScheduledCeiling() async throws {
        let rig = try await BriefingRig()
        defer { rig.cleanup() }
        // $1.01 of scheduled spend today: a $0.50 briefing would pass $1.50.
        try rig.spend(1.01, origin: .scheduled)
        #expect(await rig.tick() == nil)
        let room = try await BriefingRig(clock: rig.clock)
        defer { room.cleanup() }
        try room.spend(1.00, origin: .scheduled)
        try room.spend(50)
        #expect(await room.tick() == .daily)
        for spent in [Double.nan, .infinity, -.infinity, -0.01, 1.0000001] {
            #expect(!BriefingSchedule.hasRoom(scheduledSpentTodayUSD: spent))
        }
        #expect(BriefingSchedule.hasRoom(scheduledSpentTodayUSD: 0) && BriefingSchedule.hasRoom(scheduledSpentTodayUSD: 1))
    }

    @Test func aDailySnoozeOrMuteStopsTheWeeklyOneToo() async throws {
        for mute in [false, true] {
            let rig = try await BriefingRig()
            defer { rig.cleanup() }
            #expect(await rig.tick() == .daily)
            let daily = Suggestion.id(kind: .briefing, subject: "daily")
            if mute {
                _ = await rig.service.handle(.muteSuggestions(kind: .briefing, subject: "daily", muted: true), client: nil)
            } else {
                #expect(try SuggestionStore(store: rig.store).snooze(daily, until: rig.clock.now.addingTimeInterval(7 * 86_400)))
            }
            // Monday: the weekly one is due, and stopped.
            rig.clock.advance(by: 3 * 86_400)
            #expect(await rig.tick() == nil)
            #expect(rig.briefings.count == 1)
        }
    }

    @Test func aMessageThatCannotStartFreesTheProject() async throws {
        let rig = try await BriefingRig()
        defer { rig.cleanup() }
        try rig.store.rawDatabase.execute(
            "CREATE TRIGGER no_run BEFORE INSERT ON supervisor_runs BEGIN SELECT RAISE(ABORT, 'no'); END")
        #expect(await rig.send("Hi") == [.error(HostErrorText.storeFailure)])
        let (busy, users) = (await rig.service.busy, await rig.service.userRuns)
        #expect(busy.isEmpty && users.isEmpty)
    }
}
