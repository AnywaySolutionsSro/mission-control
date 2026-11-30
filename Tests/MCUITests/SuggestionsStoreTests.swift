import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

@MainActor
enum SuggestionFixtures {
    static let idea = Fixtures.id(901)
    static let brew = ["/opt/homebrew/bin/brew", "upgrade", "--formula", "ripgrep"]

    static func item(
        _ kind: Suggestion.Kind, _ subject: String, title: String, detail: String = "", urgency: Suggestion.Urgency = .info,
        facts: String = "1", action: Suggestion.Action = .none, project: String? = nil, age: TimeInterval = 3_600
    ) -> Suggestion {
        Suggestion(
            id: Suggestion.id(kind: kind, subject: subject), kind: kind, subject: subject, projectPath: project, title: title,
            detail: detail, urgency: urgency, facts: facts, action: action, firstSeen: Fixtures.ago(age))
    }

    static let rg = item(
        .brewFormula, "ripgrep", title: "Update ripgrep", detail: "14.1.0 → 14.1.1 (Homebrew)", facts: "14.1.0->14.1.1",
        action: .runUpdate(command: brew))
    static let npm = item(
        .npmGlobal, "typescript", title: "Update typescript", detail: "5.6.2 → 5.7.3 (npm)", facts: "5.6.2->5.7.3",
        action: .runUpdate(command: ["/opt/homebrew/bin/npm", "install", "-g", "typescript@5.7.3"]))
    static let docker = item(
        .brewCask, "docker", title: "Update docker", detail: "4.36.0 → 4.37.1 (Homebrew cask)", facts: "4.36.0->4.37.1",
        action: .copyCommand(["brew", "upgrade", "--cask", "docker"]))
    static let macOS = item(
        .macOSUpdate, "macOS Tahoe 26.2.1", title: "Security update: macOS Tahoe 26.2.1", detail: "Restart required",
        urgency: .urgent, facts: "26.2.1", action: .openSoftwareUpdate)
    static let disk = item(
        .diskPressure, "/", title: "The Studio’s disk is nearly full", detail: "18 GB free of 2 TB", urgency: .urgent,
        facts: "urgent", action: .reviewCleanup)
    static let codex = item(
        .agentUpdate, "codex", title: "Update Codex 0.172.1 → 0.172.3", facts: "0.172.1->0.172.3", action: .updateAgent(.codex))
    static let env = item(
        .environment, "p:hook:abc", title: "A hook names a file that does not exist", detail: "post-tool: ./hooks/check.sh",
        urgency: .soon, action: .openDoctor(prompt: "Why does my post-tool hook point at a missing file?"),
        project: ProjectFixtures.path)
    static let ideaItem = item(
        .idea, idea.uuidString, title: "Cache the session list", detail: "It is rebuilt on every event.",
        facts: idea.uuidString, action: .openIdea(idea), project: ProjectFixtures.path)

    static let all = [macOS, disk, env, rg, npm, docker, codex, ideaItem]
}

/// The feed's model: keys, the two-step update, progress, refusals and the link.
@MainActor
struct SuggestionsStoreTests {
    typealias S = SuggestionFixtures
    let sent = SentMessages()

    func makeModel(signer: FakePresenceSigner? = nil) -> AppModel {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        return model
    }

    func store(_ items: [Suggestion], more: Int = 0) -> SuggestionsStore {
        let store = SuggestionsStore()
        store.apply(items: items, more: more, mutes: [])
        return store
    }

    @Test func keysMoveActDismissAndSnooze() {
        let store = store([S.rg, S.npm, S.docker])
        #expect(store.selection == S.rg.id)
        #expect(store.key(.dismiss) == .dismissSuggestion(id: "brewFormula:ripgrep"))
        #expect(store.key(.down) == nil)
        #expect(store.selection == S.docker.id)
        #expect(store.key(.up) == nil)
        #expect(store.selection == S.npm.id)
        #expect(store.key(.up) == nil)
        #expect(store.selection == S.npm.id, "the top stops the keys")
        #expect(store.key(.snoozeDay) == .snoozeSuggestion(id: S.npm.id, days: 1))
        #expect(store.key(.snoozeWeek) == .snoozeSuggestion(id: "brewCask:docker", days: 7))
        #expect(store.rows.isEmpty)
        #expect(store.selection == nil)
        #expect(store.key(.dismiss) == nil)
        #expect(store.key(.act) == nil)
        store.move(1)
        #expect(store.selection == nil)
        let fresh = self.store([S.rg, S.npm, S.docker])
        fresh.selection = nil
        fresh.move(-1)
        #expect(fresh.selection == S.docker.id, "with no row chosen, ↑ starts at the bottom")
        fresh.selection = nil
        fresh.move(1)
        #expect(fresh.selection == S.rg.id, "and ↓ at the top")
        #expect(SuggestionRowModel(S.codex).command == nil)
        store.apply(items: [S.item(.agentUnsupported, "codex", title: "Codex 0.180 is not supported")], more: 0, mutes: [])
        #expect(store.key(.act) == nil, "a warning has nothing to do")
        #expect(store.armed == nil)
    }

    @Test func keysAreReadFromTheKeyboard() {
        #expect(SuggestionKey(KeyInput(key: "j", modifiers: [])) == .down)
        #expect(SuggestionKey(.down) == .down)
        #expect(SuggestionKey(KeyInput(key: "k", modifiers: [])) == .up)
        #expect(SuggestionKey(.up) == .up)
        #expect(SuggestionKey(.return) == .act)
        #expect(SuggestionKey(KeyInput(key: "d", modifiers: [])) == .dismiss)
        #expect(SuggestionKey(KeyInput(key: "s", modifiers: [])) == .snoozeDay)
        #expect(SuggestionKey(KeyInput(key: "S", modifiers: .shift)) == .snoozeWeek)
        #expect(SuggestionKey(KeyInput(key: "S", modifiers: [])) == .snoozeWeek)
        #expect(SuggestionKey(KeyInput(key: "d", modifiers: .command)) == nil, "⌘D stays the window's")
        #expect(SuggestionKey(KeyInput(key: "S", modifiers: [.shift, .command])) == nil)
        #expect(SuggestionKey(KeyInput(key: "x", modifiers: [])) == nil)
    }

    @Test func afterADismissalTheNextRowIsSelected() {
        let store = store([S.rg, S.npm, S.docker])
        store.select(S.npm.id)
        _ = store.key(.dismiss)
        #expect(store.selection == S.docker.id)
        _ = store.key(.dismiss)
        #expect(store.selection == S.rg.id, "the last row's place goes to the one above")
        // The host's next feed leaves the dismissed ones out; nothing moves.
        store.apply(items: [S.rg], more: 0, mutes: [])
        #expect(store.rows.map(\.id) == [S.rg.id])
        #expect(store.badgeCount == 1)
    }

    @Test func aFeedThatStillListsADismissedRowKeepsItHiddenUntilARefusal() {
        let store = store([S.rg, S.npm])
        _ = store.key(.dismiss)
        store.apply(items: [S.rg, S.npm], more: 2, mutes: [])
        #expect(store.rows.map(\.id) == [S.npm.id])
        #expect(store.badgeCount == 3)
        store.requestFailed("dismissSuggestion", message: "unknown suggestion")
        #expect(store.rows.map(\.id) == [S.rg.id, S.npm.id])
        store.requestFailed("dismissSuggestion", message: "unknown suggestion")
        #expect(store.rows.count == 2)
    }

    @Test func actShowsTheExactCommandBeforeAnythingIsSent() {
        let store = store([S.rg, S.npm])
        #expect(store.key(.act) == nil)
        #expect(store.armed == S.rg.id)
        #expect(store.selectedRow?.command == "/opt/homebrew/bin/brew upgrade --formula ripgrep")
        #expect(store.runs.isEmpty, "nothing was sent")
        #expect(store.key(.act) == .runSuggestedUpdate(id: S.rg.id, facts: "14.1.0->14.1.1"))
        #expect(store.armed == nil)
        #expect(store.runs[S.rg.id]?.phase == .starting)
        #expect(store.key(.act) == nil, "a run under way is never sent twice")
        // Moving away puts a shown command away; Escape does too.
        store.move(1)
        #expect(store.key(.act) == nil)
        #expect(store.armed == S.npm.id)
        #expect(store.disarm())
        #expect(!store.disarm())
        #expect(store.key(.act) == nil)
        store.move(-1)
        #expect(store.armed == nil)
    }

    @Test func aSecondUpdateWaitsForTheFirst() {
        let store = store([S.rg, S.npm])
        _ = store.key(.act)
        _ = store.key(.act)
        store.applyProgress(id: S.rg.id, state: .running, logTail: "")
        store.move(1)
        _ = store.key(.act)
        #expect(store.key(.act) == nil)
        #expect(store.runs[S.npm.id]?.result == "Not run: another update is running")
        #expect(store.runs[S.rg.id]?.phase == .running)
    }

    /// From G6's review: the host's busy refusal (an error, or a refusal for the row) never
    /// replaces the state of the row that runs.
    @Test func aBusyRefusalNeverOverwritesARunningRow() {
        let store = store([S.rg, S.npm])
        _ = store.key(.act)
        _ = store.key(.act)
        store.applyProgress(id: S.rg.id, state: .running, logTail: "$ brew upgrade --formula ripgrep\n")
        store.applyProgress(id: S.rg.id, state: .refused("another update is running"), logTail: "")
        #expect(store.runs[S.rg.id]?.phase == .running)
        #expect(store.runs[S.rg.id]?.log == ["$ brew upgrade --formula ripgrep"])
        store.requestFailed("runSuggestedUpdate", message: "another update is running")
        store.requestFailed(nil, message: "another update is running")
        #expect(store.runs[S.rg.id]?.phase == .running)
        // A click still waiting for its answer shows the refusal.
        store.applyProgress(id: S.rg.id, state: .succeeded, logTail: "")
        store.select(S.npm.id)
        _ = store.key(.act)
        _ = store.key(.act)
        store.requestFailed("runSuggestedUpdate", message: "another update is running")
        #expect(store.runs[S.npm.id]?.result == "Not run: another update is running")
        store.requestFailed("watchTimeline", message: "x")
        #expect(store.runs[S.npm.id]?.result == "Not run: another update is running")
    }

    @Test func theLogStreamsIntoItsRowAndEndsInAResultChip() {
        let store = store([S.rg, S.npm])
        _ = store.key(.act)
        _ = store.key(.act)
        store.applyProgress(id: S.rg.id, state: .running, logTail: "")
        #expect(store.runs[S.rg.id]?.log == [])
        #expect(store.runs[S.rg.id]?.result == nil)
        store.applyProgress(id: S.rg.id, state: .running, logTail: "$ brew upgrade --formula ripgrep\n==> Upgrading 1 outdated package\n")
        #expect(store.runs[S.rg.id]?.log.count == 2)
        store.applyProgress(id: S.rg.id, state: .running, logTail: "\u{1B}[31mred\u{1B}[0m\nline\u{202E}two\n")
        #expect(store.runs[S.rg.id]?.log.allSatisfy { !$0.contains("\u{1B}") && !$0.contains("\u{202E}") } == true)
        store.applyProgress(id: S.rg.id, state: .succeeded, logTail: "done\n")
        #expect(store.runs[S.rg.id]?.result == "Updated")
        // The host's next feed no longer has the package: the row stays to show its result.
        store.apply(items: [S.npm], more: 0, mutes: [])
        #expect(store.rows.map(\.id) == [S.rg.id, S.npm.id])
        #expect(store.badgeCount == 1)
        #expect(store.key(.dismiss) == nil, "a finished row leaves here only")
        #expect(store.rows.map(\.id) == [S.npm.id])
    }

    @Test func resultChipsSayHowAnUpdateEnded() {
        #expect(SuggestionRun(.failed(status: 1), logTail: "").result == "Failed · exit status 1")
        #expect(SuggestionRun(.failed(status: 124), logTail: "").result == "Stopped after 15 minutes")
        #expect(SuggestionRun(.refused("the versions changed; the list was refreshed"), logTail: "").result
            == "Not run: the versions changed; the list was refreshed")
        #expect(SuggestionRun(phase: .lost).result == "Link lost: it may still be running on the Studio")
        #expect(SuggestionRun(phase: .starting).isActive)
    }

    @Test func aLongLogKeepsItsLastLines() {
        let long = (0..<5_000).map { "line \($0) " + String(repeating: "x", count: 20) }.joined(separator: "\n") + "\n"
        let lines = SuggestionLog.lines(long)
        #expect(lines.count == SuggestionLog.maxLines)
        #expect(lines.last?.hasPrefix("line 4999") == true)
        #expect(SuggestionLog.lines("") == [])
        #expect(SuggestionLog.lines(String(repeating: "y", count: 40_000)) == [], "a cut tail starts mid-line")
        let wide = SuggestionLog.lines(String(repeating: "z", count: 1_000) + "\n")
        #expect(wide.first.map { $0.count <= SuggestionLog.lineLength } == true)
    }

    @Test func progressIsBounded() {
        let store = store([S.rg])
        store.applyProgress(id: "", state: .running, logTail: "")
        store.applyProgress(id: String(repeating: "a", count: 513), state: .running, logTail: "")
        #expect(store.runs.isEmpty)
        for n in 0..<(SuggestionsStore.maxRuns + 10) {
            store.applyProgress(id: "npmGlobal:p\(n)", state: .succeeded, logTail: "")
        }
        #expect(store.runs.count <= SuggestionsStore.maxRuns)
        store.applyProgress(id: "npmGlobal:p999", state: .running, logTail: "")
        #expect(store.runs["npmGlobal:p999"]?.phase == .running)
        for n in 0..<(SuggestionsStore.maxRuns + 2) {
            store.applyProgress(id: "npmGlobal:q\(n)", state: .running, logTail: "")
        }
        #expect(store.runs.count == SuggestionsStore.maxRuns, "running ones are never dropped for new ones")
    }

    @Test func aMalformedFeedIsBounded() {
        let hostile = SuggestionFixtures.item(.unknown, "", title: "\u{1B}]0;evil\u{07}Title\u{202E}", detail: "a\u{0}b")
        let long = Suggestion(
            id: String(repeating: "x", count: 600), kind: .npmGlobal, subject: "x", projectPath: nil, title: "t", detail: "",
            urgency: .info, facts: "", action: .none, firstSeen: Fixtures.now)
        let store = store([S.rg, S.rg, hostile, long] + (0..<60).map { S.item(.npmGlobal, "p\($0)", title: "p") }, more: -4)
        #expect(store.rows.count == SuggestionsStore.maxItems - 2, "a repeat and an over-long id are left out")
        #expect(store.more == 0)
        let row = try? #require(store.rows.first { $0.kind == .unknown })
        #expect(row?.title.contains("\u{1B}") == false)
        #expect(row?.title.contains("\u{202E}") == false)
        #expect(row?.canMute == false)
        #expect(row?.muteSubject == nil)
        #expect(row?.actionTitle == nil)
        #expect(store.mute(row!, wholeKind: true) == nil)
        let mutes = (0..<300).map { SuggestionMute(kind: .npmGlobal, subject: "p\($0)") }
        store.apply(items: [], more: 2_000_000, mutes: mutes)
        #expect(store.mutes.count == SuggestionsStore.maxMutes)
        #expect(store.more == 1_000_000)
    }

    @Test func aCommandIsOfferedOnlyWhenItReadsExactlyAsItRuns() {
        #expect(SuggestionRowModel(S.rg).action == .run(command: "/opt/homebrew/bin/brew upgrade --formula ripgrep"))
        for command in [[], ["brew", ""], ["brew", "up grade"], ["brew", "upgrade\u{200B}"], ["brew", "a\u{1B}[0m"],
                        Array(repeating: "a", count: 17), ["brew", String(repeating: "a", count: 500)]] {
            let item = S.item(.brewFormula, "x", title: "x", action: .runUpdate(command: command))
            #expect(SuggestionRowModel(item).action == .notExact, "\(command)")
            #expect(SuggestionRowModel(item).actionTitle == nil)
        }
        let cask = S.item(.brewCask, "x", title: "x", action: .copyCommand(["brew", "up grade"]))
        #expect(SuggestionRowModel(cask).action == .notExact)
        let unknownAgent = S.item(.agentUpdate, "x", title: "x", action: .updateAgent(.unknown))
        #expect(SuggestionRowModel(unknownAgent).action == .none)
        let blankDoctor = S.item(.environment, "x", title: "x", action: .openDoctor(prompt: "\u{1B}[0m"))
        #expect(SuggestionRowModel(blankDoctor).action == .none)
    }

    @Test func everyKindHasALabelAndASymbol() {
        for kind in Suggestion.Kind.allCases {
            #expect(!SuggestionRowModel.label(kind).isEmpty)
            #expect(!SuggestionRowModel.plural(kind).isEmpty)
            #expect(!SuggestionRowModel.symbol(kind).isEmpty)
        }
        let titles = [S.rg, S.docker, S.codex, S.macOS, S.disk, S.env, S.ideaItem].map { SuggestionRowModel($0).actionTitle }
        #expect(titles == ["Update…", "Copy Command", "Update…", "Open Software Update", "Review Clean-up", "Open Doctor", "Open Idea"])
        #expect(SuggestionRowModel(S.codex).asksFirst)
        #expect(!SuggestionRowModel(S.docker).asksFirst)
        #expect(SuggestionRowModel(S.ideaItem).muteSubject == ProjectFixtures.path)
        #expect(SuggestionRowModel(S.ideaItem).muteSubjectTitle == "Don’t suggest ideas for this project")
        #expect(SuggestionRowModel(S.rg).muteSubjectTitle == "Don’t suggest this again")
        #expect(SuggestionRowModel(S.rg).muteKindTitle == "Don’t suggest any Homebrew updates")
    }

    @Test(.timeLimit(.minutes(15))) func aCaskRowOffersCopyAndAMacOSRowOpensSoftwareUpdate() async throws {
        let signer = FakePresenceSigner()
        let model = makeModel(signer: signer)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("octopod-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        model.suggestions.copy = SuggestionPasteboard(pasteboard: pasteboard).write
        model.apply(.suggestions(items: [S.docker, S.macOS], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(pasteboard.string(forType: .string) == "brew upgrade --cask docker")
        #expect(model.suggestions.copied == S.docker.id)
        #expect(sent.all.isEmpty, "a cask is never updated by Octopod")
        model.actOnSuggestion(S.macOS.id, in: model.suggestions)
        #expect(model.suggestions.copied == nil)
        await confirmed(model)
        #expect(signer.signed == [.openSoftwareUpdate])
        guard case .openSoftwareUpdate(let proof)? = sent.all.last else {
            Issue.record("expected openSoftwareUpdate")
            return
        }
        #expect(proof != nil)
    }

    @Test(.timeLimit(.minutes(15))) func anUpdateIsSignedOverItsIdAndFactsAndADeclinedPromptSendsNothing() async {
        let signer = FakePresenceSigner()
        let model = makeModel(signer: signer)
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        await confirmed(model)
        #expect(signer.signed == [.runUpdate(suggestionId: S.rg.id, facts: "14.1.0->14.1.1")])
        guard case .runSuggestedUpdate(let id, let facts, let proof)? = sent.all.last else {
            Issue.record("expected runSuggestedUpdate")
            return
        }
        #expect(id == S.rg.id && facts == "14.1.0->14.1.1" && proof != nil)

        let declining = FakePresenceSigner()
        declining.declines = true
        let other = makeModel(signer: declining)
        let before = sent.all.count
        other.apply(.suggestions(items: [S.npm], more: 0, mutes: []))
        other.handleSuggestionKey(.act, in: other.suggestions)
        other.handleSuggestionKey(.act, in: other.suggestions)
        await confirmed(other)
        #expect(other.suggestions.runs[S.npm.id] == nil, "the row is as it was")
        #expect(sent.all.count == before)
        other.suggestions.cancelStart(S.npm.id)
    }

    @Test func anAgentRowSendsItsFactsAfterTheSecondReturn() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.codex], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all.isEmpty)
        #expect(SuggestionConfirmation.note(SuggestionRowModel(S.codex)).contains("Codex"))
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all == [.updateAgent(agent: .codex, facts: "0.172.1->0.172.3")])
        #expect(model.agents.updates[.codex]?.phase == .started)
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all.count == 1, "never twice while it runs")
    }

    @Test(.timeLimit(.minutes(15))) func aDeclinedAgentUpdateLeavesTheAgentAsItWas() async {
        let declining = FakePresenceSigner()
        declining.declines = true
        let model = makeModel(signer: declining)
        model.apply(.suggestions(items: [S.codex], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        await confirmed(model)
        #expect(sent.all.isEmpty && model.agents.updates[.codex]?.phase != .started)
    }

    @Test func nothingIsSentWhileDisconnectedButTheKeysStillMove() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        model.apply(ConnectionState.connecting)
        model.handleSuggestionKey(.dismiss, in: model.suggestions)
        model.handleSuggestionKey(.down, in: model.suggestions)
        #expect(model.suggestions.selection == S.npm.id)
        model.muteSuggestion(SuggestionRowModel(S.rg), wholeKind: false, in: model.suggestions)
        model.unmuteSuggestions(SuggestionMute(kind: .npmGlobal, subject: nil))
        #expect(sent.all.allSatisfy { if case .muteSuggestions = $0 { false } else if case .dismissSuggestion = $0 { false } else { true } })
    }

    @Test func theLinkSubscribesAndALostLinkLetsGoOfWaitingRows() {
        let model = makeModel()
        #expect(sent.all.isEmpty)
        model.apply(ConnectionState.connecting)
        model.apply(ConnectionState.connected)
        #expect(sent.all.isEmpty, "a model that does not follow the feed never asks for it")
        model.followSuggestions()
        #expect(sent.all == [.openSuggestions])
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.apply(.updateProgress(id: S.rg.id, state: .running, logTail: "$ brew\n"))
        model.handleSuggestionKey(.down, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(model.suggestions.armed == S.npm.id)
        model.handleSuggestionKey(.dismiss, in: model.suggestions)
        #expect(model.suggestions.rows.count == 1)
        model.apply(ConnectionState.connecting)
        #expect(model.suggestions.runs[S.rg.id] == SuggestionRun(phase: .lost, log: ["$ brew"]))
        #expect(model.suggestions.armed == nil)
        #expect(model.suggestions.rows.count == 2, "a dismissal that may be lost shows its row again")
        model.apply(ConnectionState.connected)
        #expect(sent.all.last == .openSuggestions)
    }

    @Test func aHostRefusalAnsweringTheRunIsShownOnItsRow() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        let request = ClientMessage.runSuggestedUpdate(id: S.rg.id, facts: "f").requestName
        #expect(request == SuggestionsStore.runRequest)
        model.apply(.failure(HostError(.busy, message: "another update is running", subject: HostErrorSubject(request: request))))
        #expect(model.suggestions.runs[S.rg.id]?.result == "Not run: another update is running")
        model.apply(.error("x"))
        #expect(model.suggestions.runs[S.rg.id]?.result == "Not run: another update is running")
        #expect(SuggestionsStore.dismissRequest == ClientMessage.dismissSuggestion(id: "").requestName)
        #expect(SuggestionsStore.snoozeRequest == ClientMessage.snoozeSuggestion(id: "", days: 1).requestName)
        #expect(SuggestionsStore.muteRequest == ClientMessage.muteSuggestions(kind: .idea, subject: nil, muted: true).requestName)
        #expect(SuggestionsStore.softwareUpdateRequest == ClientMessage.openSoftwareUpdate().requestName)
    }

    @Test func aNewSuggestionChangesOnlyTheBadge() throws {
        let model = makeModel()
        model.show(.sessions)
        model.select(session: Fixtures.sessions[0].id)
        let composer = model.focusComposer()
        let focus = model.focus
        let selection = model.selection
        let blur = model.blurToken
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        #expect(model.isComposerFocused == composer)
        #expect(model.focus == focus)
        #expect(model.selection == selection)
        #expect(model.blurToken == blur)
        #expect(model.toast == nil)
        #expect(model.review == nil && model.palette == nil && !model.isComposingSession)
        #expect(Sidebar.count(for: .home, model: model) == 1)
        model.apply(.suggestions(items: [S.rg, S.macOS], more: 3, mutes: []))
        #expect(Sidebar.count(for: .home, model: model) == 5)
        #expect(model.selection == selection)
    }

    @Test func rowsOpenTheDoctorAnIdeaAndTheCleanUp() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.env, S.ideaItem, S.disk], more: 0, mutes: []))
        model.actOnSuggestion(S.env.id, in: model.suggestions)
        #expect(model.supervisorPanel.isDoctor)
        #expect(model.supervisorPanel.draft == "Why does my post-tool hook point at a missing file?")
        #expect(model.supervisorPanel.isFocused)
        #expect(!sent.all.contains { if case .sendSupervisorMessage = $0 { true } else { false } }, "the user sends it")
        model.actOnSuggestion(S.disk.id, in: model.suggestions)
        #expect(model.selection.area == .home)
        #expect(sent.all.contains(.scanLeftovers))
        model.actOnSuggestion(S.ideaItem.id, in: model.suggestions)
        #expect(model.selection.projectPath == ProjectFixtures.path)
        let orphan = S.item(.idea, Fixtures.id(77).uuidString, title: "x", action: .openIdea(Fixtures.id(77)))
        model.suggestions.open(SuggestionRowModel(orphan))
        model.suggestions.open(SuggestionRowModel(S.rg))
        #expect(model.selection.projectPath == ProjectFixtures.path)
    }

    @Test func aMuteHidesItsRowsAndSettingsUndoesIt() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm, S.ideaItem], more: 0, mutes: []))
        model.muteSuggestion(SuggestionRowModel(S.rg), wholeKind: false, in: model.suggestions)
        #expect(sent.all.last == .muteSuggestions(kind: .brewFormula, subject: "ripgrep", muted: true))
        #expect(model.suggestions.rows.map(\.id) == [S.npm.id, S.ideaItem.id])
        model.muteSuggestion(SuggestionRowModel(S.ideaItem), wholeKind: false, in: model.suggestions)
        #expect(sent.all.last == .muteSuggestions(kind: .idea, subject: ProjectFixtures.path, muted: true))
        model.muteSuggestion(SuggestionRowModel(S.npm), wholeKind: true, in: model.suggestions)
        #expect(sent.all.last == .muteSuggestions(kind: .npmGlobal, subject: nil, muted: true))
        #expect(model.suggestions.rows.isEmpty)
        let orphanIdea = S.item(.idea, Fixtures.id(78).uuidString, title: "x", action: .openIdea(Fixtures.id(78)))
        let count = sent.all.count
        model.muteSuggestion(SuggestionRowModel(orphanIdea), wholeKind: false, in: model.suggestions)
        #expect(sent.all.count == count, "an idea with no project has no subject to mute")
        model.unmuteSuggestions(SuggestionMute(kind: .brewFormula, subject: "ripgrep"))
        #expect(sent.all.last == .muteSuggestions(kind: .brewFormula, subject: "ripgrep", muted: false))
    }

    @Test func aProjectPageShowsItsOwnProblemsAndNotItsIdeas() {
        let model = Models.projectPage()
        let sent = sent
        model.onSend = { sent.record($0) }
        #expect(model.projectFeed?.rows.isEmpty == true, "a state with no suggestions shows none")
        let other = S.item(.environment, "p:x", title: "Other", project: "/Users/me/code/other")
        let state = ProjectSupervisorState(
            projectPath: ProjectFixtures.path, summary: nil, ideas: [], thread: [], busy: false,
            suggestions: [S.env, S.ideaItem, other])
        model.apply(.projectState(state))
        let feed = model.projectFeed
        #expect(feed?.rows.map(\.id) == [S.env.id])
        model.apply(.projectState(ProjectSupervisorState(
            projectPath: "/Users/me/code/other", summary: nil, ideas: [], thread: [], busy: false, suggestions: [other])))
        #expect(model.projectFeed === feed)
        #expect(feed?.rows.map(\.id) == [S.env.id])
        model.handleSuggestionKey(.dismiss, in: feed!)
        #expect(sent.all.last == .dismissSuggestion(id: S.env.id))
        model.apply(.failure(HostError(.unknownItem, message: "unknown suggestion", subject: HostErrorSubject(request: "dismissSuggestion"))))
        #expect(feed?.rows.map(\.id) == [S.env.id])
        model.handleSuggestionKey(.dismiss, in: feed!)
        #expect(feed?.rows.isEmpty == true)
        model.apply(ConnectionState.connecting)
        #expect(feed?.rows.map(\.id) == [S.env.id], "a dismissal that may be lost shows its row again")
        model.closeProjectPage()
        #expect(model.projectFeed == nil)
    }

    @Test func escapePutsACommandAwayThenLeavesTheFeed() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        let blur = model.blurToken
        model.leaveSuggestions(model.suggestions)
        #expect(model.suggestions.armed == nil)
        #expect(model.blurToken == blur)
        model.leaveSuggestions(model.suggestions)
        #expect(model.blurToken == blur + 1)
    }

    @Test func aNotificationClickShowsItsRow() {
        let model = makeModel()
        model.show(.inbox)
        model.apply(.suggestions(items: [S.rg, S.macOS], more: 0, mutes: []))
        model.showSuggestion(S.macOS.id)
        #expect(model.selection.area == .home)
        #expect(model.suggestions.selection == S.macOS.id)
        model.showSuggestion("unknown:id")
        #expect(model.suggestions.selection == S.macOS.id)
    }
}
