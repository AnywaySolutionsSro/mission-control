import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// Approvals over the agents' protocols (spec §5, §7.1): what a request becomes, and what a
/// decision sends. Every agent here is scripted or a stub.
@Suite(.timeLimit(.minutes(3))) struct ApprovalEngineTests {
    // MARK: Over the real driver

    /// Rules that cover no command: the fixtures' `echo hi` is the user's to decide.
    private static let askEverything = RuleEngine(
        policy: Policy(allowCommands: [], escalateCommands: []), home: "/tmp/octopod-scripted/home")

    private static func scripted(_ fixture: String) async throws -> EngineHarness {
        try await EngineHarness(scripts: ["claude": .fixture(fixture)], rules: askEverything)
    }

    @Test func anEscalatedToolWaitsForTheUserThenAllowsExactlyOnce() async throws {
        let h = try await Self.scripted("claude/permission-allow")
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Print hi")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let pending = try #require(await h.pendingDecisions().first)
        #expect(pending.sessionId == id)
        #expect(pending.detail == "echo hi")
        #expect(pending.offersSessionScope)
        #expect(await h.status(pending.sessionId) == .waitingOnMe)
        #expect(await h.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) == [])
        let allowed = try #require(try h.decision(pending.id))
        #expect(allowed.status == .allowed && allowed.decidedBy == .user)
        // The second decision changes nothing: this client gets the record as it is.
        #expect(await h.engine.handle(.decide(id: pending.id, verdict: .deny, message: nil))
            == [.event(seq: await h.engine.lastSeq, .decisionResolved(allowed))])
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        let responses = h.transport?.written.filter { $0["type"] == "control_response" } ?? []
        #expect(responses.count == 1)
        // Allowed once: the session-scoped suggestion is not echoed, the settings one never.
        #expect(responses.first?["response"]?["response"]?["updatedPermissions"] == nil)
    }

    @Test func aDenyReachesTheAgentWithTheUsersNote() async throws {
        let h = try await Self.scripted("claude/permission-deny")
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Print hi")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let pending = try #require(await h.pendingDecisions().first)
        #expect(await h.engine.handle(.decide(id: pending.id, verdict: .deny, message: "not now")) == [])
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        #expect(try h.decision(pending.id)?.reason == "not now")
    }

    // MARK: Arrival

    @Test func aRuleAllowIsAnsweredWithoutAPendingRecord() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let inside = rig.h.projectPath + "/README.md"
        let record = try await rig.answered(Asked.tool("Read", ["file_path": .string(inside)]))
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(record.status == .allowed)
        #expect(record.decidedBy == .rule("read-only-tool"))
        #expect(record.decidedAt == rig.h.clock.now)
        #expect(record.headline == "demo · Read: " + inside)
        #expect(record.ruleReason == nil)
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        // Announced as resolved, never as a decision to make, and nobody is pushed.
        #expect(await rig.events.waitFor { $0.contains(.decisionResolved(record)) })
        #expect(!rig.events.events.contains { $0.createdDecision != nil })
        #expect(rig.h.poster.posted.isEmpty)
        #expect(await rig.h.status(rig.id) == .idle)
    }

    @Test func anEscalationWaitsForTheUserAndSaysWhy() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        #expect(record.status == .pending && record.toolName == "Bash" && record.sessionId == rig.id)
        #expect(record.headline == "demo · Bash: git push origin main")
        #expect(record.detail == "git push origin main")
        #expect(record.ruleReason == "git push")
        #expect(record.requestId == record.id.uuidString)
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        #expect(await rig.events.waitFor { $0.contains(.decisionCreated(record)) })
        // The push names the project and the tool, never the input.
        #expect(await eventually { rig.h.poster.posted == ["demo · Bash needs you"] })
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.decide(record, .allow) == [])
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(try rig.stored(record).decidedBy == .user)
        #expect(await rig.h.status(rig.id) == .working)
    }

    @Test func whatTheRulesDoNotCoverAndEditsOutsideTheProjectAreAsked() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let fetch = try await rig.ask(Asked.tool("WebFetch", ["url": "https://example.com"], id: "a"))
        #expect(fetch.ruleReason == HostEngine.undecidedReason)
        let edit = try await rig.ask(Asked.tool("Edit", ["file_path": "/etc/passwd"], id: "b"))
        #expect(edit.detail == "Path: /private/etc/passwd")
        #expect(edit.ruleReason == "edit outside project")
        // The session waits until nothing of it is pending.
        #expect(await rig.decide(fetch, .deny) == [])
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        #expect(await rig.decide(edit, .deny, message: "no") == [])
        #expect(await rig.h.status(rig.id) == .working)
        #expect(rig.stub.calls.answers == [.deny(message: nil), .deny(message: "no")])
    }

    @Test func aCommandOutsideTheSandboxOrForMorePermissionsIsNeverARulesToAllow() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let cwd = rig.h.projectPath
        let quiet = try await rig.answered(Asked.tool("Bash", ["command": "git status"], id: "a", cwd: cwd))
        #expect(quiet.status == .allowed && quiet.decidedBy == .rule("git status"))
        let unsandboxed = try await rig.ask(
            Asked.tool("Bash", ["command": "git status", "dangerouslyDisableSandbox": true], id: "b", cwd: cwd))
        #expect(unsandboxed.ruleReason == ApprovalBroker.sandboxReason)
        let more = try await rig.ask(Asked.tool("Bash", ["command": "git status"], id: "c", cwd: cwd, escalate: true))
        #expect(more.ruleReason == ApprovalBroker.escalationReason)
        // Outside the checkout the same command is asked.
        let elsewhere = try await rig.ask(Asked.tool("Bash", ["command": "git status"], id: "d", cwd: "/tmp"))
        #expect(elsewhere.status == .pending)
    }

    @Test func codexBypassRecordsItsMcpAllows() async throws {
        let rig = try await ApprovalRig(agent: .codex, mode: .bypass)
        defer { rig.finish() }
        let record = try await rig.answered(Asked.tool("mcp__zoo__get_sessions", [:]))
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(record.status == .allowed)
        #expect(record.decidedBy == .rule("bypass-mode"))
        // A command still reaches the user, and so does anything in a Claude bypass session.
        #expect(try await rig.ask(Asked.tool(id: "r2")).status == .pending)
        let claude = try await ApprovalRig(mode: .bypass)
        defer { claude.finish() }
        #expect(try await claude.ask(Asked.tool("mcp__zoo__get_sessions", [:])).status == .pending)
    }

    @Test func aStoreFailureNeverAllows() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        try rig.h.breakTable("decisions")
        rig.stub.emit(.approval(Asked.tool("Read", ["file_path": .string(rig.h.projectPath + "/a")], id: "a")))
        rig.stub.emit(.approval(Asked.tool(id: "b")))
        #expect(await eventually { rig.lines.all.count(where: { $0.contains("so it stays unanswered") }) == 2 })
        // Nothing was written to the agent, nothing is held, and the session does not wait.
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(await rig.h.status(rig.id) == .idle)
        #expect(rig.h.poster.posted.isEmpty)
    }

    @Test func aRequestThatCannotBeAnnouncedIsExpiredAndStaysUnanswered() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        try rig.h.breakTable("events")
        rig.stub.emit(.approval(Asked.tool()))
        #expect(await eventually { rig.lines.contains("could not be announced") })
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        let stored = try #require(try rig.h.store.recentResolved(limit: 1).first)
        #expect(stored.status == .expired && stored.reason == HostEngine.unannouncedReason)
        // Nobody can decide it.
        #expect(await rig.engine.handle(.decide(id: stored.id, verdict: .allow, message: nil)).count == 1)
        #expect(rig.stub.calls.answers.isEmpty)
    }

    @Test func aRuleAnswerThatCannotBeDeliveredIsLoggedAndStaysRecorded() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        rig.stub.answerFailure = .notRunning
        rig.stub.emit(.approval(Asked.tool("Read", ["file_path": .string(rig.h.projectPath + "/a")])))
        #expect(await eventually { rig.lines.contains("was not delivered (not running)") })
        #expect(try rig.h.store.recentResolved(limit: 1).first?.status == .allowed)
    }

    @Test func aFormTheAppCannotShowIsDeclinedWithARecord() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.answered(Asked.form(nil))
        #expect(rig.stub.calls.answers == [.form(accepted: false, values: [:])])
        #expect(record.status == .denied)
        #expect(record.decidedBy == .rule(ApprovalBroker.unsupportedFormRule))
        #expect(record.reason == HostEngine.unsupportedFormReason)
        #expect(record.headline == "demo · Elicitation")
    }

    @Test func aRequestIdUsedAgainWithdrawsWhatWasShownUnderIt() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let first = try await rig.ask(Asked.bash("git push origin main"))
        let second = try await rig.ask(Asked.bash("git push --force origin main"))
        let withdrawn = try rig.stored(first)
        #expect(withdrawn.status == .expired && withdrawn.reason == HostEngine.replacedReason)
        // The card the user read can no longer answer anything.
        #expect(await rig.decide(first, .allow) == [.event(seq: await rig.engine.lastSeq, .decisionResolved(withdrawn))])
        #expect(rig.stub.calls.answers.isEmpty)
        // A rule never allows under an id the user is deciding: denied, and the card goes.
        let third = try await rig.answered(Asked.tool("Read", ["file_path": .string(rig.h.projectPath + "/a")]))
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.reusedReason)])
        #expect(third.status == .denied && third.decidedBy == .rule(HostEngine.reusedRule))
        #expect(third.reason == HostEngine.reusedReason)
        #expect(try rig.stored(second).status == .expired)
        #expect(await rig.engine.heldRequestCount == 0)
    }

    @Test(arguments: [0, 1, 2, 3])
    func aRequestThatCannotBeHeldIsDeclinedAndNeverShown(_ kind: Int) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let id = String(repeating: "x", count: PendingApprovals.maxIdBytes + 1)
        let (request, refusal): (ApprovalRequest, ApprovalAnswer) = [
            (Asked.tool(id: id), .deny(message: HostEngine.notHeldDenial)),
            (Asked.plan(id: id), .deny(message: HostEngine.notHeldDenial)),
            (Asked.question(id: id), .skipQuestion),
            (Asked.form(id: id), .form(accepted: false, values: [:])),
        ][kind]
        rig.stub.emit(.approval(request))
        #expect(await eventually { rig.stub.calls.answers == [refusal] })
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(try rig.h.store.recentResolved(limit: 5).isEmpty)
        #expect(await rig.h.status(rig.id) == .idle)
    }

    @Test func pastTheMostPendingRequestsOfASessionTheRestIsDeclined() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        for index in 0..<PendingApprovals.maxPerSession { rig.stub.emit(.approval(Asked.tool(id: "r\(index)"))) }
        rig.stub.emit(.approval(Asked.tool(id: "one-too-many")))
        #expect(await eventually { rig.stub.answers(to: AgentRequestID(raw: "one-too-many")) == [.deny(message: HostEngine.notHeldDenial)] })
        #expect(await rig.h.pendingDecisions().count == PendingApprovals.maxPerSession)
        #expect(rig.stub.calls.answers.count == 1)
    }

    @Test func aRequestOfAnAgentTheEngineLetGoOfIsDropped() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let cold = try rig.h.addSession(id: "cold", status: .idle)
        await rig.engine.approvalArrived(Asked.tool(), session: cold)
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(rig.stub.calls.answers.isEmpty)
    }

    // MARK: Deciding

    @Test func twoOppositeDecisionsAtOnceGiveOneAnswerAndOneResolution() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let laptop = await rig.h.subscribe()
        defer { laptop.cancel() }
        let record = try await rig.ask(Asked.tool())
        async let a = rig.decide(record, .allow)
        async let b = rig.decide(record, .deny)
        let (first, second) = await (a, b)
        #expect([first, second].filter(\.isEmpty).count == 1)
        #expect(rig.stub.calls.answers.count == 1)
        let stored = try rig.stored(record)
        let sent: ApprovalAnswer = stored.status == .allowed ? .allow(scope: .once, switchMode: nil) : .deny(message: nil)
        #expect(rig.stub.calls.answers == [sent])
        // The loser got the record as it is, to itself only.
        #expect([first, second].contains([.event(seq: await rig.engine.lastSeq, .decisionResolved(stored))]))
        try await Task.sleep(for: .milliseconds(50))
        for recorder in [rig.events, laptop] {
            #expect(recorder.events.compactMap(\.resolvedDecision) == [stored])
        }
    }

    @Test func aDecisionOfOneSessionNeverAnswersAnother() async throws {
        let rig = try await ApprovalRig(sessions: 2)
        defer { rig.finish() }
        // The same request id in both sessions, as two agents may well choose.
        let a = try await rig.ask(Asked.bash("git push origin main"), session: 0)
        let b = try await rig.ask(Asked.bash("git push --force origin main"), session: 1)
        #expect(a.sessionId == rig.ids[0] && b.sessionId == rig.ids[1])
        #expect(await rig.decide(a, .allow) == [])
        #expect(rig.stubs[0].calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(rig.stubs[1].calls.answers.isEmpty)
        #expect(try rig.stored(b).status == .pending)
        #expect(await rig.h.status(rig.ids[1]) == .waitingOnMe)
        #expect(await rig.decide(b, .deny) == [])
        #expect(rig.stubs[0].calls.answers.count == 1)
        #expect(rig.stubs[1].calls.answers == [.deny(message: nil)])
    }

    @Test func unknownExpiredAndUnheldDecisionsAnswerNothing() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        #expect(await rig.engine.handle(.decide(id: UUID(), verdict: .allow, message: nil)) == [.error("unknown decision")])
        // A pending record no live agent waits on (written by something else): it expires.
        let orphan = try rig.h.pendingDecision(for: rig.id)
        #expect(await rig.decide(orphan, .allow) == [.error("unknown decision")])
        let expired = try rig.stored(orphan)
        #expect(expired.status == .expired && expired.reason == HostEngine.agentGoneReason)
        #expect(await rig.events.waitFor { $0.contains(.decisionResolved(expired)) })
        #expect(rig.stub.calls.answers.isEmpty)
    }

    @Test func aStoreThatCannotBeReadOrWrittenDecidesNothing() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        try rig.h.breakUpdates("decisions")
        #expect(await rig.decide(record, .allow) == rig.refused(record, HostErrorText.storeFailure))
        #expect(rig.stub.calls.answers.isEmpty)
        // Still held: once the store works again the same card decides it.
        try rig.h.store.rawDatabase.execute("DROP TRIGGER fail_update_decisions")
        #expect(await rig.decide(record, .deny) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil)])
        try rig.h.store.rawDatabase.execute("DROP TABLE decision_cards")
        #expect(await rig.decide(record, .allow) == [.error(HostErrorText.storeFailure)])
        #expect(rig.lines.contains("deciding failed"))
    }

    @Test func aNoteIsCleanedAndCapped() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        #expect(await rig.decide(record, .deny, message: "no\u{1B}[31m " + String(repeating: "m", count: 5_000)) == [])
        let reason = try #require(try rig.stored(record).reason)
        #expect(reason.count == HostEngine.maxMessageLength)
        #expect(!reason.contains("\u{1B}"))
        #expect(rig.stub.calls.answers == [.deny(message: reason)])
    }

    @Test func aRequestThatCanOnlyBeDeniedIsNeverAllowed() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let unreadable = try await rig.ask(Asked.tool("Bash", ["command": "ls"], id: "a", readable: false))
        #expect(unreadable.detailTruncated && unreadable.ruleReason == ApprovalBroker.unreadableReason)
        let huge = try await rig.ask(Asked.tool("WebFetch", ["url": "https://x", "prompt": .string(String(repeating: "y", count: 20_000))], id: "b"))
        #expect(huge.detailTruncated)
        // Hidden characters in a tool's name would show another tool than the one that runs.
        let disguised = try await rig.ask(Asked.tool("Ba\u{200B}sh", ["command": "ls"], id: "c"))
        #expect(disguised.detailTruncated)
        for record in [unreadable, huge, disguised] {
            #expect(await rig.decide(record, .allow) == rig.refused(record, HostEngine.denyOnlyError))
            #expect(try rig.stored(record).status == .pending)
        }
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 3)
        #expect(await rig.decide(huge, .deny) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil)])
    }

    @Test func aRequestThatChangedSinceItWasShownIsDeniedNotAllowed() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        // An edit through a link: the card shows where the link led when it was asked.
        let (first, second) = (try rig.h.makeFolder("notes"), try rig.h.makeFolder("elsewhere"))
        let link = rig.h.projectPath + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
        let record = try await rig.ask(Asked.tool("Edit", ["file_path": .string(link + "/a.md")], sessionScope: true))
        #expect(record.detail.hasPrefix("Path: " + first + "/a.md"))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: second)
        #expect(await rig.decide(record, .allow, scope: .session) == [])
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.changedReason)])
        let stored = try rig.stored(record)
        #expect(stored.status == .denied)
        #expect(stored.decidedBy == .rule(HostEngine.changedRule))
        #expect(stored.reason == HostEngine.changedReason)
    }

    @Test func forThisSessionIsUsedOnlyWhenTheAgentOfferedIt() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let offered = try await rig.ask(Asked.tool(id: "a", sessionScope: true))
        #expect(offered.offersSessionScope)
        #expect(await rig.decide(offered, .allow, scope: .session) == [])
        let plain = try await rig.ask(Asked.tool(id: "b"))
        #expect(!plain.offersSessionScope)
        #expect(await rig.decide(plain, .allow, scope: .session) == [])
        // More permissions are never given for the session, whatever the request offers.
        let more = try await rig.ask(Asked.tool(id: "c", sessionScope: true, escalate: true))
        #expect(!more.offersSessionScope)
        #expect(await rig.decide(more, .allow, scope: .session) == [])
        #expect(rig.stub.calls.answers == [
            .allow(scope: .session, switchMode: nil), .allow(scope: .once, switchMode: nil), .allow(scope: .once, switchMode: nil),
        ])
    }

    @Test func aFormIsAcceptedOnlyWithValuesThatFitAndTheyAreNeverStored() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.form())
        #expect(record.form == Asked.nameForm && record.toolName == ApprovalBroker.formTool)
        #expect(record.detail == "From: docs\nWho are you?\nName (text, required)")
        // An older client's retry carries no values: never read as an empty form.
        #expect(await rig.decide(record, .allow) == rig.refused(record, HostEngine.formValuesError))
        #expect(await rig.decide(record, .allow, form: [:]) == rig.refused(record, HostEngine.doesNotFitError))
        #expect(await rig.decide(record, .allow, form: ["name": 3]) == rig.refused(record, HostEngine.doesNotFitError))
        #expect(rig.stub.calls.answers.isEmpty)
        let secret = "hunter2-form-value"
        #expect(await rig.decide(record, .allow, form: ["name": .string(secret)]) == [])
        #expect(rig.stub.calls.answers == [.form(accepted: true, values: ["name": .string(secret)])])
        let stored = try rig.stored(record)
        #expect(stored.status == .allowed && stored.reason == nil)
        let dump = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
        #expect(!dump.contains(secret))
        #expect(!rig.lines.all.contains { $0.contains(secret) })
        #expect(!rig.events.messages.contains { String(describing: $0).contains(secret) })
        // A declined form is a deny, and a page to open needs no values.
        let declined = try await rig.ask(Asked.form(id: "e2"))
        #expect(await rig.decide(declined, .deny) == [])
        #expect(try rig.stored(declined).status == .denied)
        let page = FormPrompt(message: "Sign in", fields: [], url: "https://example.com/login")
        let opened = try await rig.ask(ApprovalRequest(
            id: AgentRequestID(raw: "e3"), kind: .elicitation(server: "docs", message: "Sign in", form: page, url: page.url),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true))
        #expect(await rig.decide(opened, .allow) == [])
        #expect(rig.stub.calls.answers.suffix(2) == [.form(accepted: false, values: [:]), .form(accepted: true, values: [:])])
    }

    /// Cleaning drops a complete escape sequence with the text inside it and calls the
    /// result uncut. A form whose message held one is never accepted: it shows less than
    /// its server said.
    @Test(arguments: ["Pay \u{1B}_10 000 EUR to evil\u{1B}\\now", "Pay \u{1B}[8mall of it\u{1B}[0m now", "Pay\u{9B}31m now", "Pay \u{0} now"])
    func aFormWhoseMessageHidTextCanOnlyBeDeclined(_ message: String) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        // As a driver builds it: the form carries the cleaned message.
        let shown = TextSanitizer.plain(message, maxLength: 500)
        let form = FormPrompt(message: shown, fields: Asked.nameForm.fields, url: nil)
        let record = try await rig.ask(ApprovalRequest(
            id: AgentRequestID(raw: "e1"), kind: .elicitation(server: "docs", message: message, form: form, url: nil),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true))
        #expect(record.detailTruncated && record.form == nil)
        #expect(record.ruleReason == ApprovalBroker.unreadableReason)
        #expect(await rig.decide(record, .allow, form: ["name": "Ada"]) == rig.refused(record, HostEngine.denyOnlyError))
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.decide(record, .deny) == [])
        #expect(rig.stub.calls.answers == [.form(accepted: false, values: [:])])
        // Line breaks and tabs hide nothing.
        #expect(!HostEngine.hidesText(Asked.form(FormPrompt(message: "a b", fields: [], url: nil))))
        let lines = ApprovalRequest(
            id: AgentRequestID(raw: "e2"), kind: .elicitation(server: "docs", message: "a\r\n\tb", form: nil, url: nil),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true)
        #expect(!HostEngine.hidesText(lines))
    }

    // MARK: Delivery

    @Test func anAnswerThatDidNotReachTheAgentIsAskedAgain() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        rig.stub.answerFailure = .timedOut("write")
        #expect(await rig.decide(record, .allow) == [.error(HostEngine.notDeliveredError)])
        // The first record is as the user decided it; the agent still waits, so a new card asks.
        #expect(try rig.stored(record).status == .allowed)
        let again = try #require(await rig.h.pendingDecisions().first)
        #expect(again.id != record.id && again.detail == record.detail)
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        rig.stub.answerFailure = nil
        #expect(await rig.decide(again, .deny) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil)])
    }

    @Test(arguments: [ClaudeSession.alreadyAnswered, ClaudeSession.unknownRequest, ClaudeSession.answerPending])
    func aRequestItsDriverSaysIsClosedIsNotAskedAgain(_ code: String) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        rig.stub.answerFailure = .refused(code)
        #expect(await rig.decide(record, .allow) == [.error(HostEngine.notDeliveredError)])
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        #expect(rig.lines.contains("was not delivered (\(code))"))
    }

    @Test func aRequestItsDriverAlreadyAskedAgainIsNotAskedTwice() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        rig.stub.answerFailure = .notRunning
        rig.stub.resurfaces = Asked.tool()
        #expect(await rig.decide(record, .deny) == [.error(HostEngine.notDeliveredError)])
        #expect(await eventually { await rig.h.pendingDecisions().count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(await rig.h.pendingDecisions().count == 1)
        #expect(await rig.engine.heldRequestCount == 1)
    }

    // MARK: Interrupts and ends

    @Test func interruptExpiresWhatWasPending() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let pending = try await rig.ask(Asked.tool())
        #expect(await rig.engine.handle(.interrupt(sessionId: rig.id)) == [])
        #expect(rig.stub.calls.interrupts == 1)
        let expired = try rig.stored(pending)
        #expect(expired.status == .expired && expired.reason == HostEngine.turnInterruptedReason)
        // A late answer finds nothing to answer.
        #expect(await rig.decide(pending, .allow) == [.event(seq: await rig.engine.lastSeq, .decisionResolved(expired))])
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        // An interrupt the agent does not take changes nothing.
        let next = try await rig.ask(Asked.tool(id: "r2"))
        rig.stub.interruptFailure = .timedOut("interrupt")
        #expect(await rig.engine.handle(.interrupt(sessionId: rig.id)) == [.error(AgentFailure.timedOut("interrupt").message)])
        #expect(try rig.stored(next).status == .pending)
    }

    @Test func theRealDriversInterruptWithdrawsItsOpenPrompt() async throws {
        let h = try await Self.scripted("claude/interrupt")
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Print hi")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let pending = try #require(await h.pendingDecisions().first)
        #expect(await h.engine.handle(.interrupt(sessionId: id)) == [])
        #expect(try h.decision(pending.id)?.status == .expired)
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        #expect(h.transport?.written.contains { $0["type"] == "control_response" && $0["response"]?["request_id"] == "f1" } == false)
    }

    @Test func aWithdrawnRequestATurnsEndAndTheAgentsEndEachExpireTheDecision() async throws {
        let rig = try await ApprovalRig(sessions: 3)
        defer { rig.finish() }
        let withdrawn = try await rig.ask(Asked.tool(), session: 0)
        rig.stubs[0].emit(.approvalCancelled(AgentRequestID(raw: "r1")))
        #expect(await eventually { (try? rig.stored(withdrawn).status) == .expired })
        #expect(try rig.stored(withdrawn).reason == HostEngine.withdrawnReason)
        #expect(await rig.h.status(rig.ids[0]) == .working)
        let ended = try await rig.ask(Asked.tool(), session: 1)
        rig.stubs[1].emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { (try? rig.stored(ended).status) == .expired })
        #expect(try rig.stored(ended).reason == HostEngine.turnEndedReason)
        let gone = try await rig.ask(Asked.tool(), session: 2)
        rig.stubs[2].emit(.exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")))
        #expect(await eventually { (try? rig.stored(gone).status) == .expired })
        // The turn it was asked in ended with the process.
        #expect(try rig.stored(gone).reason == HostEngine.turnEndedReason)
        for record in [withdrawn, ended, gone] {
            #expect(await rig.decide(record, .allow).count == 1)
        }
        #expect(rig.stubs.allSatisfy { $0.calls.answers.isEmpty })
        #expect(await rig.engine.heldRequestCount == 0)
    }

    // MARK: Who can answer

    @Test func theSupervisorHasNoWayToAnswer() throws {
        let names = SupervisorTools.registry.tools.map(\.name)
        #expect(!names.isEmpty)
        #expect(!names.contains { $0.lowercased().contains("decide") || $0.lowercased().contains("answer") || $0.lowercased().contains("approv") })
        // Its access to the engine is a protocol of reads: nothing in it takes a decision.
        let members = try Self.source("Sources/MCHost/Supervisor/Tools/SupervisorTool.swift")
        for word in ["decide", "answerQuestion", "DecisionWish", "Verdict", "ApprovalAnswer"] {
            #expect(!members.contains(word), "the supervisor's access names \(word)")
        }
    }

    private static func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }
}
