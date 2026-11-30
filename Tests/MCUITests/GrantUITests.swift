import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Standing grants on the client (assistant spec §7.3, §8.4): the chip on every client, the
/// sheet that only the user can give a grant from, ⌃⌘., the activity list, and nothing at all
/// while the host has grants off.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct GrantUITests {
    static let path = ProjectFixtures.path
    static let revokeAll = KeyInput(key: ".", modifiers: [.control, .command])

    static func grant(_ scope: SupervisorGrant.Scope = .startSessions(max: 3, modes: [.plan], worktreeOnly: true), id: Int = 1,
                      minutesLeft: Double = 102, uses: Int = 0) -> SupervisorGrant {
        SupervisorGrant(
            id: Fixtures.id(1_000 + id), scope: scope, projectPath: path, goalId: nil, createdAt: Fixtures.ago(600),
            expiresAt: Fixtures.now.addingTimeInterval(minutesLeft * 60), uses: uses, revokedAt: nil)!
    }

    /// A connected client of a host that serves grants, with them `enabled` and `live`.
    static func model(enabled: Bool = true, live: [SupervisorGrant] = [], sessions: [String] = [],
                      signer: FakePresenceSigner? = nil) -> (AppModel, SentMessages) {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(hostFeatures: [.supervisorAssistant, .assistantEdits, .grants])
        model.apply(.grants(GrantsState(enabled: enabled, live: live, sessions: sessions)))
        return (model, sent)
    }

    @Test func theGrantsAreOpenedOncePerLinkOnAHostThatServesThem() {
        let (model, sent) = Self.model()
        #expect(sent.all == [.openGrants])
        model.apply(hostFeatures: [.supervisorAssistant, .grants])
        #expect(sent.all == [.openGrants])
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        #expect(sent.all == [.openGrants, .openGrants])
        // An older host is asked nothing.
        let older = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let none = SentMessages()
        older.onSend = { none.record($0) }
        older.apply(.connected)
        older.apply(hostFeatures: [.supervisorAssistant])
        #expect(none.all.isEmpty && !older.grantsAvailable && older.liveGrants.isEmpty)
    }

    @Test func revokeAllTakesOneChordAndStopsTheNextUse() {
        let (model, sent) = Self.model(live: [Self.grant()])
        sent.clear()
        #expect(model.handle(Self.revokeAll))
        #expect(sent.all == [.revokeGrants(id: nil)])
        // While composing a session too: one chord, from anywhere.
        model.beginNewSession()
        #expect(model.handle(Self.revokeAll))
        #expect(sent.all.filter { if case .revokeGrants = $0 { true } else { false } } == [.revokeGrants(id: nil), .revokeGrants(id: nil)])
        // With no live grant the key does nothing.
        model.apply(.grants(GrantsState(enabled: true, live: [], sessions: [])))
        #expect(!model.handle(Self.revokeAll))
        #expect(ShortcutCatalog.hint(for: .revokeAllGrants) == "⌃⌘.")
        #expect(GrantChip.revokeAllTitle == "Revoke all grants (⌃⌘.)")
    }

    @Test func oneGrantIsRevokedWithOrWithoutItsSessions() {
        let (model, sent) = Self.model(live: [Self.grant()])
        sent.clear()
        model.revokeGrant(Self.grant().id)
        model.revokeGrant(Self.grant().id, interruptSessions: true)
        model.requestGrantActivity()
        #expect(sent.all == [.revokeGrants(id: Self.grant().id), .revokeGrants(id: Self.grant().id, interruptSessions: true), .auditEntries])
    }

    @Test func withTheSettingOffThereIsNoSheetNoRowAndNoShortcutHint() {
        let (model, sent) = Self.model(enabled: false, live: [Self.grant()])
        sent.clear()
        #expect(!model.grantsAvailable)
        model.openGrantSheet(for: AssistantFixtures.goal())
        model.openGrantSheet(proposed: GrantDraft(scope: .controlOwnSessions, projectPath: Self.path, durationSeconds: 60)!)
        #expect(model.grants.sheet == nil)
        #expect(!model.activeShortcuts.contains { $0.intent == .revokeAllGrants })
        model.giveGrant()
        #expect(sent.all.isEmpty)
        // On: the goal row's entry opens the sheet, and the overlay lists ⌃⌘.
        model.apply(.grants(GrantsState(enabled: true, live: [], sessions: [])))
        #expect(model.activeShortcuts.contains { $0.intent == .revokeAllGrants })
        model.openGrantSheet(for: AssistantFixtures.goal())
        #expect(model.grants.sheet?.goalId == AssistantFixtures.goalId)
        // Off again: the sheet closes.
        model.apply(.grants(.off))
        #expect(model.grants.sheet == nil)
        // A goal that is not active, or of no project, has no entry.
        model.apply(.grants(GrantsState(enabled: true, live: [], sessions: [])))
        model.openGrantSheet(for: AssistantFixtures.goal(status: .done))
        model.openGrantSheet(for: AssistantFixtures.goal(project: nil))
        #expect(model.grants.sheet == nil)
    }

    @Test func aGrantIsGivenOnlyAfterTouchIDForExactlyWhatTheSheetShows() async {
        let signer = FakePresenceSigner()
        let (model, sent) = Self.model(signer: signer)
        sent.clear()
        model.openGrantSheet(for: AssistantFixtures.goal())
        var draft = try! #require(model.grants.sheet)
        draft.count = 2
        draft.allowsRules = true
        model.updateGrantSheet(draft)
        let expected = try! #require(draft.draft)
        model.giveGrant()
        #expect(await waitUntil { !sent.all.isEmpty })
        #expect(signer.signed == [.giveGrant(expected)])
        guard case .giveGrant(let given, let proof?) = sent.all.first else { Issue.record("not a signed grant"); return }
        #expect(given == expected && given.scope == .startSessions(max: 2, modes: [.plan, .rules], worktreeOnly: true) && proof.signature.count > 0)
        // The host's state with the grant closes the sheet; a second click sent nothing meanwhile.
        model.giveGrant()
        #expect(sent.all.count == 1)
        let given2 = SupervisorGrant(id: UUID(), scope: given.scope, projectPath: Self.path, goalId: given.goalId, createdAt: Fixtures.now,
                                     expiresAt: Fixtures.now.addingTimeInterval(7_200), uses: 0, revokedAt: nil)!
        model.apply(.grants(GrantsState(enabled: true, live: [given2], sessions: [])))
        #expect(model.grants.sheet == nil && !model.grants.giving)
    }

    @Test func aDeclinedOrRefusedGrantKeepsTheSheet() async {
        let signer = FakePresenceSigner()
        signer.declines = true
        let (model, sent) = Self.model(signer: signer)
        sent.clear()
        model.openGrantSheet(for: AssistantFixtures.goal())
        model.giveGrant()
        #expect(await waitUntil { !model.grants.giving })
        #expect(sent.all.isEmpty && model.grants.sheet != nil)
        // Without a key, this Mac authenticates first; declined, nothing is sent.
        let (plain, plainSent) = Self.model()
        plainSent.clear()
        let auth = FakeAuthenticator()
        auth.passes = false
        plain.grants.authenticator = auth
        plain.openGrantSheet(for: AssistantFixtures.goal())
        plain.giveGrant()
        #expect(await waitUntil { !plain.grants.giving })
        #expect(plainSent.all.isEmpty && auth.reasons == [AppModel.grantAuthenticationReason])
        // Passed: sent without a proof; the Studio's refusal keeps the sheet as it was.
        auth.passes = true
        plain.giveGrant()
        #expect(await waitUntil { plainSent.all.count == 1 })
        plain.apply(.failure(HostError(.refused, message: "confirm on this Mac to give a grant",
                                       subject: HostErrorSubject(request: RequestName.giveGrant))))
        #expect(plain.grants.sheet != nil && !plain.grants.giving)
        // No way to ask at all: nothing is sent.
        let (bare, bareSent) = Self.model()
        bareSent.clear()
        bare.openGrantSheet(for: AssistantFixtures.goal())
        bare.giveGrant()
        #expect(bareSent.all.isEmpty && !bare.grants.giving)
    }

    @Test func aProposedGrantOnlyFillsTheSheetIn() {
        let (model, sent) = Self.model()
        sent.clear()
        let draft = GrantDraft(scope: .messageOwnSessions(maxPerHour: 6), projectPath: Self.path, durationSeconds: 5_400)!
        model.openGrantSheet(proposed: draft)
        let sheet = model.grants.sheet
        #expect(sheet?.kind == .messageOwnSessions && sheet?.count == 6 && sheet?.hours == 2 && sheet?.draft?.durationSeconds == 7_200)
        #expect(sent.all.isEmpty)
        model.closeGrantSheet()
        #expect(model.grants.sheet == nil)
        let proposals = ActionProposals(.giveGrant(draft), projectPath: Self.path)
        #expect(proposals.grant == draft)
        #expect(ActionProposals(.giveGrant(draft), projectPath: "/elsewhere").grant == nil)
        #expect(ThreadActionCards.kinds(proposals, surface: .project) == [.grant])
        #expect(ThreadActionCards.kinds(proposals, surface: .panel).isEmpty)
    }

    @Test func theChipIsShownOnEveryClientWhileAnyGrantIsLive() {
        let one = Self.grant()
        #expect(GrantWords.chip([one], now: Fixtures.now) == "Supervisor may start 3 plan sessions in mission-control, in worktrees · 1 h 42 m")
        #expect(GrantWords.chip([Self.grant(uses: 2)], now: Fixtures.now)?.hasPrefix("Supervisor may start 1 plan session in") == true)
        #expect(GrantWords.chip([one, Self.grant(.controlOwnSessions, id: 2, minutesLeft: 12)], now: Fixtures.now)
            == "Supervisor has 2 grants · 12 m")
        #expect(GrantWords.chip([], now: Fixtures.now) == nil)
        #expect(GrantWords.timeLeft(until: Fixtures.now.addingTimeInterval(30), now: Fixtures.now) == "under a minute")
        // This Mac's clock never hides a grant the host says is live (it may be behind the
        // Studio's): the chip shows it, and ⌃⌘. still revokes it.
        let late = Self.grant(.messageOwnSessions(maxPerHour: 2), id: 3, minutesLeft: -1)
        let (model, sent) = Self.model(live: [one, late])
        #expect(model.liveGrants == [late, one] && model.hasLiveGrants)
        let (single, _) = Self.model(live: [late])
        #expect(single.handle(Self.revokeAll))
        #expect(GrantWords.chip([late], now: Fixtures.now)?.hasSuffix("· under a minute") == true)
        model.apply(.grants(GrantsState(enabled: true, live: [one], sessions: [])))
        sent.clear()
        let chip = VStack { GrantChip(model: model) }.frame(width: 720, height: 44)
        assertAppearances(of: chip, size: CGSize(width: 720, height: 44), named: "grant-chip")
    }

    @Test func aSessionStartedUnderAGrantCarriesTheBySupervisorChip() {
        let session = SessionInfo(id: "s-grant", name: "atelier-a11c", projectPath: Self.path, status: .working,
                                  lastActivity: Fixtures.ago(60), task: "Doing the step")
        let (model, _) = Self.model(sessions: ["s-grant"])
        model.apply(.event(seq: 1, .snapshot(sessions: [session], pending: [])))
        #expect(model.startedByGrant("s-grant") && !model.startedByGrant("s-other"))
        let row = SessionRow(model: model, row: SessionRowModel(session), isSelected: false).frame(width: 420)
        assertAppearances(of: row, size: CGSize(width: 420, height: 90), named: "by-supervisor-row")
    }

    @Test func aCardCarriedOutUnderAGrantSaysSo() {
        let brief = AssistantFixtures.brief("Step")
        let message = AssistantFixtures.message(1, .startBrief(brief))
        let (model, _) = AssistantFixtures.page([message])
        let record = AssistantFixtures.record(message)
        #expect(!model.doneUnderGrant(record))
        let byGrant = SupervisorProposal(id: record.id, messageId: message.id, action: record.action, state: .done, doneBy: .grant(UUID()))
        model.apply(.proposalUpdated(byGrant))
        #expect(model.doneUnderGrant(model.proposalRecord(messageId: message.id)))
        #expect(!model.doneUnderGrant(byGrant.with(state: .done, doneBy: .user)))
        #expect(AssistantCardFooter.grantDoneText == "Done under your grant")
    }

    @Test func theActivityListShowsGivenUsedRevokedExpired() {
        let (model, _) = Self.model()
        let rows = [GrantActivity.Kind.expired, .revoked, .used, .given, .unknown].enumerated().map { index, kind in
            GrantActivity(kind: kind, at: Fixtures.ago(Double(index) * 600), grant: Self.grant(), proposalId: kind == .used ? UUID() : nil,
                          outcome: kind == .used ? .sent : nil, messageId: kind == .used ? Fixtures.id(77) : nil)
        }
        model.apply(.auditEntries(rows))
        #expect(model.grants.activity == rows)
        #expect(rows.map { GrantWords.kind($0.kind) } == ["Expired", "Revoked", "Used", "Given", "Changed"])
        let list = ActivityList(model: model).padding().frame(width: 560).background(Palette.canvas)
            .environment(\.locale, Locale(identifier: "en_US_POSIX")).environment(\.timeZone, TimeZone(identifier: "UTC")!)
        assertAppearances(of: list, size: CGSize(width: 560, height: 260), named: "grant-activity")
    }

    @Test func theSheetSaysWhatItAllowsAndWhatItNeverDoes() {
        let (model, _) = Self.model()
        model.openGrantSheet(for: AssistantFixtures.goal())
        let draft = try! #require(model.grants.sheet)
        #expect(GrantSheet.place(draft) == "Project mission-control · goal Ship the Supervisor brain")
        #expect(GrantSheet.countText(draft) == "At most 1 session")
        var messages = draft
        messages.kind = .messageOwnSessions
        messages.count = 4
        #expect(GrantSheet.countText(messages) == "Up to 4 messages an hour" && messages.counts == 1...12)
        #expect(GrantWords.scope(.controlOwnSessions, project: Self.path) == "interrupt or compact the sessions a grant started in mission-control")
        #expect(GrantWords.scope(.messageOwnSessions(maxPerHour: 2), project: Self.path, goal: "Ship")
            == "message the sessions started for goal “Ship” in mission-control, up to 2 an hour")
        #expect(GrantWords.scope(.controlOwnSessions, project: Self.path, hasGoal: true)
            == "interrupt or compact the sessions started for a goal in mission-control")
        #expect(GrantWords.scope(.startSessions(max: 2, modes: [.plan], worktreeOnly: false), project: Self.path, goal: "Ship")
            == "start 2 plan sessions for goal “Ship” in mission-control")
        var bad = draft
        bad.hours = 9
        #expect(bad.draft == nil)
        let sheet = GrantSheetHost(model: model).frame(width: 640, height: 600)
        assertAppearances(of: sheet, size: CGSize(width: 640, height: 600), named: "grant-sheet")
    }

    @Test func revokeAllIsInThePaletteOnlyWhileAGrantIsLive() {
        let (model, sent) = Self.model(live: [Self.grant()])
        #expect(model.paletteWithPlaces(for: nil).rows.contains { $0.title == "Revoke all grants" })
        sent.clear()
        model.performSupervisorRow(.revokeGrants)
        #expect(sent.all == [.revokeGrants(id: nil)])
        model.apply(.grants(GrantsState(enabled: true, live: [], sessions: [])))
        #expect(!model.paletteWithPlaces(for: nil).rows.contains { $0.title == "Revoke all grants" })
        #expect(SupervisorPaletteRows.Row.revokeGrants.summary.contains("grant"))
    }

    @Test func aProposedGrantForAGoalThisMacDoesNotShowOpensNoSheet() {
        let (model, _) = Self.model()
        let draft = GrantDraft(scope: .controlOwnSessions, projectPath: Self.path, goalId: UUID(), durationSeconds: 3_600)!
        model.openGrantSheet(proposed: draft)
        #expect(model.grants.sheet == nil && model.toast?.message == AppModel.grantGoalUnknown)
        #expect(model.goalTitle(nil) == nil)
    }

    @Test func activityWordsSayWhatEachUseDid() {
        let words = [GrantActivity.Outcome.started, .sent, .interrupted, .compacted, .refused, .unknown].map(GrantWords.outcome)
        #expect(words == ["started a session", "sent a message", "interrupted a session", "compacted a session", "refused by the Studio",
                          "did something this version can't name"])
        #expect(GrantWords.outcome(nil) == nil)
    }
}
