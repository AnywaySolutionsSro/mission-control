import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Acting on the suggestions feed through the host (spec §17.3, §17.4): the feed for every
/// client, dismiss, snooze and mute, an update on the user's click and Software Update.
@Suite(.timeLimit(.minutes(1))) struct SuggestionEngineTests {
    static let brew = "/opt/homebrew/bin/brew"

    /// A service whose checks are the real Homebrew check over `runner` (nothing runs).
    func service(_ h: ServiceHarness, runner: any ProcessRunning = UpdateScriptRunner(fixture: "brew-outdated"),
                 checks: [any InitiativeCheck] = [BrewCheck()]) -> SupervisorService {
        let clock = h.clock
        let logs = h.logs
        let listed = [h.project.info]
        return SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { listed },
            timeline: { _ in [] }, app: SupervisorAppAccess(), runner: h.git, git: .fake, http: h.http, clock: { clock.now },
            calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } },
            initiative: InitiativeSetup(
                checks: checks, runner: runner, tools: InitiativeFixtures.homebrew,
                sleep: { try? await Task.sleep(for: .seconds(3600)) }))
    }

    /// Stores what the Homebrew check reports for the fixture.
    func stockFeed(_ h: ServiceHarness) async throws {
        let result = await BrewCheck().run(UpdateScriptRunner(fixture: "brew-outdated"), tools: InitiativeFixtures.homebrew)
        guard case .facts(let facts, _) = result else { throw CancellationError() }
        let store = SuggestionStore(store: h.store)
        for kind in [Suggestion.Kind.brewFormula, .brewCask] { try store.replace(kind: kind, with: facts.filter { $0.kind == kind }, now: h.clock.now) }
    }

    static func feed(_ messages: [ServerMessage]) -> (ids: [String], mutes: [SuggestionMute])? {
        for message in messages.reversed() {
            if case .suggestions(let items, _, let mutes) = message { return (items.map(\.id), mutes) }
        }
        return nil
    }

    static func progress(_ messages: [ServerMessage]) -> [UpdateState] {
        messages.compactMap { if case .updateProgress(_, let state, _) = $0 { state } else { nil } }
    }

    /// Same age: by id.
    static let terraform = "1.9.5->1.10.0"
    static let all = ["brewCask:docker", "brewFormula:hashicorp/tap/terraform", "brewFormula:ripgrep"]

    @Test func aLaptopNeedsPresenceToRunAnUpdateOrOpenSoftwareUpdate() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let client = ClientOutbox()
        client.setPresence(.remote(key: laptop.raw))
        let missing = [ServerMessage.error(PresenceGate.Refusal.missing.message)]
        #expect(await h.engine.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"), client: client) == missing)
        #expect(await h.engine.handle(.openSoftwareUpdate(), client: client) == missing)
        // A proof for another item, or for the other action, does not fit.
        let other = try laptop.proof(.runUpdate(suggestionId: "brewFormula:jq", facts: "14.1.0->14.1.1"), at: h.clock.now)
        #expect(await h.engine.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1", proof: other), client: client).first?.errorText
            != "supervisor not available")
        let pane = try laptop.proof(.openSoftwareUpdate, at: h.clock.now)
        #expect(await h.engine.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1", proof: pane), client: client).first?.errorText
            != "supervisor not available")
        // With the right proof the request reaches the supervisor (none in this engine).
        let proof = try laptop.proof(.runUpdate(suggestionId: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"), at: h.clock.now)
        let unavailable = [ServerMessage.error("supervisor not available")]
        #expect(await h.engine.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1", proof: proof), client: client) == unavailable)
        #expect(await h.engine.handle(.openSoftwareUpdate(proof: pane), client: client) == unavailable)
        // On the Studio itself, and for the feed's other actions, no proof is asked.
        #expect(await h.engine.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1")) == unavailable)
        for message: ClientMessage in [.openSuggestions, .closeSuggestions, .dismissSuggestion(id: "x"), .snoozeSuggestion(id: "x", days: 1),
                                       .muteSuggestions(kind: .pipUser, subject: nil, muted: true)] {
            #expect(await h.engine.handle(message, client: client) == unavailable)
        }
    }

    @Test func dismissSnoozeAndMuteUpdateTheFeedForEveryClient() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let service = service(h)
        let (a, b) = (OutboxRecorder(), OutboxRecorder())
        defer { a.stop(); b.stop() }
        #expect(Self.feed(await service.handle(.openSuggestions, client: a.outbox))?.ids == Self.all)
        #expect(Self.feed(await service.handle(.openSuggestions, client: b.outbox))?.ids == Self.all)
        #expect(await service.handle(.dismissSuggestion(id: "brewFormula:ripgrep"), client: a.outbox) == [])
        for client in [a, b] {
            #expect(await client.waitFor { Self.feed($0)?.ids == ["brewCask:docker", "brewFormula:hashicorp/tap/terraform"] })
        }
        #expect(await service.handle(.snoozeSuggestion(id: "brewCask:docker", days: 1), client: b.outbox) == [])
        #expect(await b.waitFor { Self.feed($0)?.ids == ["brewFormula:hashicorp/tap/terraform"] })
        h.clock.advance(by: 86_401)
        await service.pushChangedFeeds()
        #expect(await a.waitFor { Self.feed($0)?.ids == ["brewCask:docker", "brewFormula:hashicorp/tap/terraform"] })
        #expect(await service.handle(.muteSuggestions(kind: .brewFormula, subject: nil, muted: true), client: a.outbox) == [])
        let muted = [SuggestionMute(kind: .brewFormula, subject: nil)]
        #expect(await b.waitFor { Self.feed($0)?.ids == ["brewCask:docker"] && Self.feed($0)?.mutes == muted })
        #expect(await service.handle(.muteSuggestions(kind: .brewFormula, subject: nil, muted: false), client: a.outbox) == [])
        #expect(await b.waitFor { Self.feed($0)?.mutes == [] && Self.feed($0)?.ids.count == 2 })
        #expect(await service.handle(.muteSuggestions(kind: .brewCask, subject: "docker", muted: true), client: a.outbox) == [])
        #expect(await a.waitFor { Self.feed($0)?.mutes == [SuggestionMute(kind: .brewCask, subject: "docker")] })
        // A client that closed the feed gets no more of it; nothing changed, nothing is sent.
        #expect(await service.handle(.closeSuggestions, client: b.outbox) == [])
        await SupervisorInitiativeTests.flush(b)
        let before = b.messages.count
        await service.pushChangedFeeds()
        #expect(await service.handle(.dismissSuggestion(id: "brewFormula:hashicorp/tap/terraform"), client: a.outbox) == [])
        #expect(await a.waitFor { Self.feed($0)?.ids == [] })
        await SupervisorInitiativeTests.flush(b)
        #expect(b.messages.count == before + 1)
        #expect(await service.handle(.openSuggestions, client: nil) == [.error("no client channel")])
        await service.clientGone(a.outbox.id)
        await service.pushChangedFeeds()
        #expect(await service.sentHome == nil)
    }

    @Test func refusalsChangeNothing() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let service = service(h)
        let unknown = [ServerMessage.error("unknown suggestion")]
        #expect(await service.handle(.dismissSuggestion(id: "brewFormula:nothing"), client: nil) == unknown)
        let tooLong = [ServerMessage.error("suggestion id too long")]
        #expect(await service.handle(.dismissSuggestion(id: String(repeating: "a", count: 600)), client: nil) == tooLong)
        #expect(await service.handle(.snoozeSuggestion(id: String(repeating: "a", count: 600), days: 1), client: nil) == tooLong)
        #expect(await service.handle(.snoozeSuggestion(id: "npmGlobal:nothing", days: 7), client: nil) == unknown)
        #expect(await service.handle(.dismissSuggestion(id: "idea:\(UUID().uuidString)"), client: nil) == unknown)
        #expect(await service.handle(.snoozeSuggestion(id: "idea:\(UUID().uuidString)", days: 1), client: nil) == unknown)
        #expect(await service.handle(.muteSuggestions(kind: .unknown, subject: nil, muted: true), client: nil) == [.error("unknown kind")])
        for subject in ["", "a\nb", "a\u{202E}b", String(repeating: "a", count: 513)] {
            #expect(await service.handle(.muteSuggestions(kind: .pipUser, subject: subject, muted: true), client: nil)
                == [.error("invalid subject")])
        }
        #expect(try SuggestionStore(store: h.store).mutes().isEmpty)
        #expect(await service.suggestions(projectPath: nil).items.map(\.id) == Self.all)
        // A store that cannot be written is said, never ignored.
        try h.store.withDatabase { try $0.execute("DROP TABLE supervisor_suggestion_mutes") }
        #expect(await service.handle(.muteSuggestions(kind: .pipUser, subject: nil, muted: true), client: nil)
            == [.error(HostErrorText.storeFailure)])
        #expect(await service.homeFeed() == .suggestions(items: [], more: 0, mutes: []))
    }

    @Test func snoozeAcceptsOnlyOneOrSevenDays() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let service = service(h)
        let x = "brewFormula:ripgrep"
        for days in [365, 0, -1, 2, 30] {
            #expect(await service.handle(.snoozeSuggestion(id: x, days: days), client: nil) == [.error("snooze is 1 day or 1 week")])
        }
        #expect(await service.suggestions(projectPath: nil).items.count == 3)
        #expect(await service.handle(.snoozeSuggestion(id: x, days: 7), client: nil) == [])
        h.clock.advance(by: 6 * 86_400)
        #expect(await !service.suggestions(projectPath: nil).items.map(\.id).contains(x))
        h.clock.advance(by: 86_400)
        #expect(await service.suggestions(projectPath: nil).items.map(\.id).contains(x))
    }

    @Test func ideasAreDismissedSnoozedAndMutedFromTheFeed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let ideas = [SupervisorInitiativeTests.idea("Add tests", project: h.path), SupervisorInitiativeTests.idea("Cache", project: h.path, at: 1)]
        try SupervisorInitiativeTests().insert(ideas, into: h)
        let service = service(h)
        let ids = ideas.map { "idea:\($0.id.uuidString)" }
        #expect(await service.suggestions(projectPath: h.path).items.map(\.id) == ids)
        #expect(await service.handle(.snoozeSuggestion(id: ids[0], days: 1), client: nil) == [])
        #expect(await service.suggestions(projectPath: h.path).items.map(\.id) == [ids[1]])
        #expect(await service.suggestions(projectPath: nil).items.map(\.id) == [ids[1]])
        #expect(try await service.ideasPaused(projectPath: h.path, now: h.clock.now))
        // Snoozed again: the later time counts. The row is never an item of its own.
        #expect(await service.handle(.snoozeSuggestion(id: ids[0], days: 7), client: nil) == [])
        h.clock.advance(by: 2 * 86_400)
        #expect(try SuggestionStore(store: h.store).visible(now: h.clock.now, projectPath: nil).items.isEmpty)
        #expect(await service.suggestions(projectPath: h.path).items.map(\.id) == [ids[1]])
        #expect(await service.handle(.dismissSuggestion(id: ids[1]), client: nil) == [])
        #expect(try SupervisorStore(store: h.store).idea(id: ideas[1].id)?.status == .dismissed)
        #expect(await service.handle(.snoozeSuggestion(id: ids[1], days: 1), client: nil) == [.error("unknown suggestion")])
        h.clock.advance(by: 6 * 86_400)
        #expect(await service.suggestions(projectPath: nil).items.map(\.id) == [ids[0]])
        // Muting the project's ideas (its exact path) hides them on Home and on its page.
        #expect(await service.handle(.muteSuggestions(kind: .idea, subject: h.path, muted: true), client: nil) == [])
        #expect(await service.suggestions(projectPath: h.path).items.isEmpty)
        #expect(await service.suggestions(projectPath: nil).items.isEmpty)
    }

    @Test func anUpdateRunsOnTheClickAndRefreshesTheFeed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let runner = UpdateScriptRunner(fixture: "brew-outdated", update: .output(status: 0, stdout: Data("==> Upgrading ripgrep\n".utf8)))
        let service = service(h, runner: runner)
        let (requester, watcher) = (OutboxRecorder(), OutboxRecorder())
        defer { requester.stop(); watcher.stop() }
        _ = await service.handle(.openSuggestions, client: watcher.outbox)
        _ = await service.handle(.openSuggestions, client: requester.outbox)
        let reply = await service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"), client: requester.outbox)
        #expect(reply == [.updateProgress(id: "brewFormula:ripgrep", state: .running, logTail: "")])
        await service.waitForUpdate()
        #expect(runner.calls.map(\.args) == [["outdated", "--json=v2"], ["upgrade", "--formula", "ripgrep"]])
        for client in [requester, watcher] {
            #expect(await client.waitFor { Self.progress($0).last == .succeeded && Self.progress($0).dropLast().allSatisfy { $0 == .running } })
            #expect(await client.waitFor { Self.feed($0)?.ids == ["brewCask:docker", "brewFormula:hashicorp/tap/terraform"] })
        }
        #expect(requester.messages.contains(.updateProgress(
            id: "brewFormula:ripgrep", state: .succeeded, logTail: "$ brew upgrade --formula ripgrep\n==> Upgrading ripgrep")))
        #expect(await service.updating == nil)
    }

    @Test func aTickBetweenDrawingAndClickingRefusesTheRun() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let drawn = "14.1.0->14.1.1"
        // A check stores newer versions after the card was drawn; the re-check agrees with it.
        let newer = #"{"formulae":[{"name":"ripgrep","installed_versions":["14.1.0"],"current_version":"14.1.2"}],"casks":[]}"#
        let runner = UpdateScriptRunner(check: .output(status: 0, stdout: Data(newer.utf8)))
        let service = service(h, runner: runner)
        let result = await BrewCheck().run(runner, tools: InitiativeFixtures.homebrew)
        guard case .facts(let facts, _) = result else { throw CancellationError() }
        try SuggestionStore(store: h.store).replace(kind: .brewFormula, with: facts, now: h.clock.now)
        let before = runner.calls.count
        #expect(await service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: drawn), client: nil)
            == [.updateProgress(id: "brewFormula:ripgrep", state: .refused("the versions changed; the list was refreshed"), logTail: "")])
        #expect(runner.calls.count == before)
        // Anything but the stored bytes is refused.
        #expect(await service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.2\u{301}"), client: nil)
            == [.updateProgress(id: "brewFormula:ripgrep", state: .refused("the versions changed; the list was refreshed"), logTail: "")])
        // The card redrawn with the new versions runs.
        #expect(await service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.2"), client: nil)
            == [.updateProgress(id: "brewFormula:ripgrep", state: .running, logTail: "")])
        await service.waitForUpdate()
        #expect(runner.calls.last?.args == ["upgrade", "--formula", "ripgrep"])
    }

    @Test func mutesStopAtTwoHundredSoEveryOneCanBeListed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let service = service(h)
        for index in 0..<200 {
            #expect(await service.handle(.muteSuggestions(kind: .npmGlobal, subject: "package-\(index)", muted: true), client: nil) == [])
        }
        #expect(await service.handle(.muteSuggestions(kind: .npmGlobal, subject: "one-more", muted: true), client: nil)
            == [.error("unmute something first")])
        // Muting one already muted is no new mute; unmuting makes room.
        #expect(await service.handle(.muteSuggestions(kind: .npmGlobal, subject: "package-0", muted: true), client: nil) == [])
        #expect(await service.handle(.muteSuggestions(kind: .npmGlobal, subject: "package-0", muted: false), client: nil) == [])
        #expect(await service.handle(.muteSuggestions(kind: .npmGlobal, subject: "one-more", muted: true), client: nil) == [])
        guard case .suggestions(_, _, let mutes) = await service.homeFeed() else { throw CancellationError() }
        #expect(mutes.count == 200 && mutes.contains(SuggestionMute(kind: .npmGlobal, subject: "one-more")))
    }

    @Test func aChangedOrUnrunnableItemIsRefusedAndTheListRefreshed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        // Since the check, ripgrep went to 14.1.2 and terraform was updated.
        let newer = #"{"formulae":[{"name":"ripgrep","installed_versions":["14.1.0"],"current_version":"14.1.2"}],"casks":[]}"#
        let runner = UpdateScriptRunner(check: .output(status: 0, stdout: Data(newer.utf8)))
        let service = service(h, runner: runner)
        _ = await service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"), client: nil)
        await service.waitForUpdate()
        #expect(runner.calls.count == 1)
        let items = await service.suggestions(projectPath: nil).items
        #expect(items.map(\.id) == ["brewFormula:ripgrep"] && items.first?.facts == "14.1.0->14.1.2")
        func refused(_ id: String, facts: String = "1->2") async -> [ServerMessage] { await service.handle(.runSuggestedUpdate(id: id, facts: facts), client: nil) }
        #expect(await refused("brewFormula:nothing") == [.updateProgress(id: "brewFormula:nothing", state: .refused("no such suggestion"), logTail: "")])
        let long = String(repeating: "a", count: 600)
        #expect(await refused(long) == [.error("suggestion id too long")])
        let disk = SuggestionFact(kind: .diskPressure, subject: "home", projectPath: nil, title: "", detail: "", urgency: .soon, facts: "low",
                                  action: .reviewCleanup)
        let pip = SuggestionFact(kind: .pipUser, subject: "requests", projectPath: nil, title: "", detail: "", urgency: .info,
                                 facts: "1->2", action: .none)
        try SuggestionStore(store: h.store).replace(kind: .diskPressure, with: [disk], now: h.clock.now)
        try SuggestionStore(store: h.store).replace(kind: .pipUser, with: [pip], now: h.clock.now)
        #expect(await refused("diskPressure:home") == [.updateProgress(id: "diskPressure:home", state: .refused(UpdateRunner.Refusal.notRunnable), logTail: "")])
        // No check of this service covers pip.
        #expect(await refused("pipUser:requests") == [.updateProgress(id: "pipUser:requests", state: .refused(UpdateRunner.Refusal.notRunnable), logTail: "")])
        #expect(runner.calls.count == 1)
    }

    @Test func oneUpdateAtATimeAndTheToolGoneEmptiesItsItems() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let gate = CheckGate()
        let runner = UpdateScriptRunner(check: .output(status: 0, stdout: InitiativeFixtures.data("brew-outdated")), gate: gate)
        let service = service(h, runner: runner)
        _ = await service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"), client: nil)
        // An error, not a refusal: the running row keeps its state.
        let busy = ServerMessage.error("another update is running")
        #expect(await service.handle(.runSuggestedUpdate(id: "brewFormula:hashicorp/tap/terraform", facts: Self.terraform), client: nil) == [busy])
        gate.release()
        await service.waitForUpdate()
        // A failed update keeps the item (the re-check still reports it).
        let failing = UpdateScriptRunner(fixture: "brew-outdated", update: .output(status: 1, stdout: Data("Error: no bottle".utf8)))
        let second = self.service(h, runner: failing)
        _ = await second.handle(.runSuggestedUpdate(id: "brewFormula:hashicorp/tap/terraform", facts: Self.terraform), client: nil)
        await second.waitForUpdate()
        #expect(await second.suggestions(projectPath: nil).items.map(\.id).contains("brewFormula:hashicorp/tap/terraform"))
        // Homebrew uninstalled since: the re-check finds nothing to run and the items go.
        let gone = SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { [] }, timeline: { _ in [] },
            runner: h.git, git: .fake, http: h.http, clock: { Date(timeIntervalSince1970: 1_800_000_000) }, calendar: TestCalendar.utc, log: { _ in },
            initiative: InitiativeSetup(
                checks: [BrewCheck()], runner: CheckRunner(""), tools: InitiativeFixtures.none,
                sleep: { try? await Task.sleep(for: .seconds(3600)) }))
        _ = await gone.handle(.runSuggestedUpdate(id: "brewCask:docker", facts: "4.30.0->4.31.0"), client: nil)
        _ = await gone.handle(.runSuggestedUpdate(id: "brewFormula:hashicorp/tap/terraform", facts: Self.terraform), client: nil)
        await gone.waitForUpdate()
        #expect(await gone.suggestions(projectPath: nil).items.isEmpty)
    }

    @Test func aCaskOrMacOSItemSaysWhyAndSoftwareUpdateOpensOnTheStudio() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let runner = CheckRunner("")
        let service = service(h, runner: runner)
        #expect(await service.handle(.runSuggestedUpdate(id: "brewCask:docker", facts: "4.30.0->4.31.0"), client: nil)
            == [.updateProgress(id: "brewCask:docker", state: .refused("a cask is updated by hand: copy its command"), logTail: "")])
        #expect(await service.handle(.openSoftwareUpdate(), client: nil) == [])
        #expect(runner.calls == [CheckRunner.Call(executable: "/usr/bin/open", args: [UpdateRunner.softwareUpdateURL])])
        let failing = self.service(h, runner: CheckRunner(status: 1, ""))
        #expect(await failing.handle(.openSoftwareUpdate(), client: nil) == [.error("Software Update could not be opened")])
        // A host without checks (no folder for them) runs nothing.
        #expect(await h.service.handle(.openSoftwareUpdate(), client: nil) == [.error(SupervisorService.updatesUnavailable)])
        #expect(await h.service.handle(.runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"), client: nil)
            == [.error(SupervisorService.updatesUnavailable)])
        #expect(await h.service.handleSuggestions(.listProjects, client: nil) == [.error("not a suggestions message")])
    }

    /// G8's items act through their own buttons (`updateAgent`, the Doctor): `runSuggestedUpdate`
    /// with their exact facts never runs anything for them, even with the checks in the service.
    @Test func agentAndEnvironmentItemsAreNeverRunAsAnUpdate() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let agents = [AgentCliCheckTests.status(.codex, "0.160.4", latest: "0.172.3", update: true)]
        let environment = EnvironmentCheck.facts(
            AgentSetupReport(lines: [], problems: [.init(code: AgentSetupCheck.hookFileMissing, text: "codex hook 0 (Stop) names ~/x")]),
            mcp: [McpServerInfo(name: "github", state: .needsAuth, toolCount: nil)], projectPath: h.project.info.path)
        let facts = AgentCliCheck.facts(agents, supportedCodexMinor: AgentCliCheckTests.minor) + environment
        let store = SuggestionStore(store: h.store)
        for kind in [Suggestion.Kind.agentUpdate, .agentUnsupported, .environment] {
            try store.replace(kind: kind, with: facts.filter { $0.kind == kind }, now: h.clock.now)
        }
        let runner = UpdateScriptRunner(fixture: "brew-outdated")
        let service = service(h, runner: runner, checks: [BrewCheck(), AgentCliInitiative(agents: { agents }),
                                                         EnvironmentInitiative(sources: .none, agents: { agents }, sessionState: { _ in nil })])
        #expect(facts.count == 4)
        for fact in facts {
            let reply = await service.handle(.runSuggestedUpdate(id: fact.id, facts: fact.facts), client: nil)
            #expect(reply == [.updateProgress(id: fact.id, state: .refused(UpdateRunner.Refusal.notRunnable), logTail: "")], "\(fact.id)")
        }
        #expect(runner.calls.isEmpty)
    }

    @Test func anUpdateRefusesWhatItCannotReadAndSaysWhatItCannotStore() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try await stockFeed(h)
        let failing = UpdateScriptRunner(check: .output(status: 1, stdout: Data()))
        let rechecking = service(h, runner: failing)
        let id = "brewFormula:ripgrep", facts = "14.1.0->14.1.1"
        // A re-check that fails runs nothing and leaves the list as it was.
        #expect(await rechecking.handle(.runSuggestedUpdate(id: id, facts: facts), client: nil)
            == [.updateProgress(id: id, state: .running, logTail: "")])
        await rechecking.waitForUpdate()
        #expect(!failing.calls.contains { $0.args.first == "upgrade" })
        #expect(await rechecking.suggestions(projectPath: nil).items.map(\.id) == Self.all)
        // A list that cannot be stored after the update is logged.
        let db = h.store.rawDatabase
        for event in ["INSERT", "UPDATE", "DELETE"] {
            try db.execute("CREATE TRIGGER keep_\(event) BEFORE \(event) ON supervisor_suggestions BEGIN SELECT RAISE(ABORT, 'locked'); END")
        }
        let working = service(h, runner: UpdateScriptRunner(fixture: "brew-outdated"))
        #expect(await working.handle(.runSuggestedUpdate(id: id, facts: facts), client: nil)
            == [.updateProgress(id: id, state: .running, logTail: "")])
        await working.waitForUpdate()
        #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot refresh the suggestions after an update") })
        for event in ["INSERT", "UPDATE", "DELETE"] { try db.execute("DROP TRIGGER keep_\(event)") }
        // A row whose kind and action this host cannot read is no update.
        try db.execute("UPDATE supervisor_suggestions SET kind = 'weird', action = 'nope' WHERE id = ?", [.text(id)])
        #expect(await working.handle(.runSuggestedUpdate(id: id, facts: facts), client: nil)
            == [.updateProgress(id: id, state: .refused(UpdateRunner.refusal(for: .unknown)), logTail: "")])
        // A store that cannot be read refuses.
        try GrantRefusalTests.breakTable("supervisor_suggestions", in: h.store)
        #expect(await working.handle(.runSuggestedUpdate(id: id, facts: facts), client: nil) == [.error(HostErrorText.storeFailure)])
    }

    @Test func closingTheFeedNeedsNoClientAndAnIdeaThatCannotBeDismissedSaysSo() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let idea = SupervisorInitiativeTests.idea("Add tests", project: h.path)
        try SupervisorInitiativeTests().insert([idea], into: h)
        let service = service(h)
        let watcher = OutboxRecorder()
        defer { watcher.stop() }
        _ = await service.handle(.openSuggestions, client: watcher.outbox)
        // A close with no client leaves every client that opened the feed.
        #expect(await service.handle(.closeSuggestions, client: nil) == [])
        #expect(await service.subscribers[SupervisorService.suggestionsKey]?.count == 1)
        let id = "idea:\(idea.id.uuidString)"
        try h.store.rawDatabase.execute(
            "CREATE TRIGGER keep_ideas BEFORE UPDATE ON supervisor_ideas BEGIN SELECT RAISE(ABORT, 'locked'); END")
        #expect(await service.handle(.dismissSuggestion(id: id), client: nil) == [.error(HostErrorText.storeFailure)])
        #expect(try SupervisorStore(store: h.store).idea(id: idea.id)?.status == .new)
    }

}
