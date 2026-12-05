import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A debounce sleep on a clock the test moves: each sleeper wakes once the clock passes its
/// deadline, cancelled or not (a cancelled one then gives up by itself).
@MainActor
final class VirtualSleep {
    private(set) var now: Duration = .zero
    private var sleepers: [(deadline: Duration, wake: CheckedContinuation<Void, Never>)] = []

    var waiting: Int { sleepers.count }

    func sleep(_ duration: Duration) async {
        await withCheckedContinuation { sleepers.append((now + duration, $0)) }
    }

    func advance(_ duration: Duration) {
        now += duration
        let due = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { $0.deadline <= now }
        due.forEach { $0.wake.resume() }
    }
}

/// The picker in the model: the debounce, answers, keys, accepting and sending (spec §8a).
@MainActor
struct MentionModelTests {
    static let id = CommandPaletteTests.id
    let sent = SentMessages()

    /// A host that searches files (`structuredSessions`) unless `features` says otherwise.
    func makeModel(
        catalog: SessionCatalog? = MentionPickerTests.claudeCatalog, sleep: VirtualSleep? = nil,
        features: Set<HostFeature> = [.ping, .structuredSessions]
    ) -> AppModel {
        let model = CommandModelTests().makeModel(catalog: catalog)
        model.apply(hostFeatures: features)
        let sent = sent
        model.onSend = { sent.record($0) }
        if let sleep {
            model.mentionSleep = { duration in await sleep.sleep(duration) }
        }
        return model
    }

    var searches: [ClientMessage] {
        sent.all.filter { if case .searchFiles = $0 { true } else { false } }
    }

    /// Types `text` into the draft with the caret at its end, as the editor reports it.
    func type(_ text: String, in model: AppModel, caret: Int? = nil) {
        model.setComposerDraft(text, for: Self.id)
        model.composerCaretMoved(sessionId: Self.id, text: text, caret: caret ?? text.utf16.count)
    }

    /// Waits by polls (`eventually`) until the model's search task sleeps on `sleep`: an event
    /// the test then answers by moving the virtual clock.
    func waitForSleepers(_ count: Int, _ sleep: VirtualSleep) async {
        #expect(await eventually { sleep.waiting >= count })
    }

    // MARK: Budget (spec §8a.1)

    /// Three keystrokes 20 ms apart ask the host once, 60 ms after the last.
    @Test func typingQuicklySendsOneSearch() async {
        let sleep = VirtualSleep()
        let model = makeModel(sleep: sleep)
        for (step, text) in ["@H", "@Ho", "@Hos"].enumerated() {
            type(text, in: model)
            await waitForSleepers(step + 1, sleep)
            sleep.advance(.milliseconds(20))
        }
        #expect(searches.isEmpty)
        sleep.advance(.milliseconds(39))
        await Task.yield()
        #expect(searches.isEmpty)
        sleep.advance(.milliseconds(1))
        // Sent, then waiting out the answer's timeout.
        await waitForSleepers(1, sleep)
        #expect(searches.count == 1)
        sleep.advance(AppModel.mentionSearchTimeout)
        await model.mentionSearch?.value
        guard case .searchFiles(let sessionId, let query, let requestId) = searches.first else { return }
        #expect(sessionId == Self.id && query == "Hos" && requestId == model.mentionPicker?.requestId)
    }

    /// A host that doesn't announce structured sessions is never asked: agents and skills
    /// only, and no "Searching files…".
    @Test func anOlderHostIsNotAskedForFiles() async {
        let model = makeModel(features: [.ping])
        type("@pla", in: model)
        #expect(model.mentionSearch == nil)
        #expect(model.mentionPicker?.rows.map(\.name) == ["planner"])
        #expect(!model.isSearchingMentions)
        #expect(!model.canSearchFiles)
        model.apply(hostFeatures: [.ping])
        #expect(model.hostFeatures == [.ping])
    }

    /// No answer within the timeout, or an error from the host: the wait ends, the rows stay.
    @Test func aSearchEndsOnATimeoutOrAnError() async {
        let sleep = VirtualSleep()
        let model = makeModel(sleep: sleep)
        type("@pla", in: model)
        await waitForSleepers(1, sleep)
        sleep.advance(AppModel.mentionDebounce)
        await waitForSleepers(1, sleep)
        #expect(searches.count == 1)
        #expect(model.isSearchingMentions)
        sleep.advance(AppModel.mentionSearchTimeout)
        await model.mentionSearch?.value
        #expect(!model.isSearchingMentions)
        #expect(model.mentionPicker?.rows.map(\.name) == ["planner"])

        type("@plan", in: model)
        #expect(model.isSearchingMentions)
        model.apply(.error("not available"))
        #expect(!model.isSearchingMentions)

        // OLD3: a current host's error ends only the search it names.
        type("@plann", in: model)
        let asked = model.mentionPicker?.requestId
        #expect(model.isSearchingMentions && asked != nil)
        model.apply(.failure(HostError(.failed, message: "x", subject: HostErrorSubject(request: "listChanges", sessionId: Self.id))))
        model.apply(.failure(HostError(.failed, message: "x", subject: HostErrorSubject(request: RequestName.searchFiles, itemId: UUID().uuidString))))
        #expect(model.isSearchingMentions)
        model.apply(.failure(HostError(.unavailable, message: "not available", subject: HostErrorSubject(
            request: RequestName.searchFiles, sessionId: Self.id, itemId: asked?.uuidString))))
        #expect(!model.isSearchingMentions)
        model.closeMentionPicker()
        model.endMentionSearch()
        #expect(model.mentionPicker == nil)
    }

    /// The agents need no host: they are listed in the same update as the keystroke.
    @Test func agentsAreListedWithTheKeystroke() {
        let model = makeModel()
        type("ask @code", in: model)
        #expect(model.mentionPicker?.rows.map(\.name) == ["code-reviewer"])
        #expect(model.isSearchingMentions)
    }

    /// The real debounce: after 60 ms of quiet the search goes once.
    @Test func theRealDebounceSendsAfterItsDelay() async {
        let model = makeModel()
        type("@Pack", in: model)
        #expect(await eventually { !searches.isEmpty })
        #expect(searches.count == 1)
        model.closeMentionPicker()
    }

    @Test func noSearchGoesForAClosedPickerOrWhileOffline() {
        let model = makeModel()
        type("@Ho", in: model)
        let search = ClientMessage.searchFiles(sessionId: Self.id, query: "Ho", requestId: model.mentionPicker!.requestId!)
        model.apply(.reconnecting(attempt: 1))
        model.sendMentionSearch(search)
        #expect(!model.isSearchingMentions)
        // Typed while the link is down: no search is even scheduled.
        type("@Hox", in: model)
        #expect(model.mentionSearch == nil)
        type("@Ho", in: model)
        let retyped = ClientMessage.searchFiles(sessionId: Self.id, query: "Ho", requestId: model.mentionPicker!.requestId!)
        model.apply(.connected)
        model.sendMentionSearch(search)
        model.sendMentionSearch(.searchFiles(sessionId: Self.id, query: "Ho", requestId: UUID()))
        model.sendMentionSearch(.interrupt(sessionId: Self.id))
        #expect(searches.isEmpty)
        model.sendMentionSearch(retyped)
        #expect(searches.count == 1)
        model.closeMentionPicker()
        model.sendMentionSearch(retyped)
        #expect(searches.count == 1)
        #expect(!model.isSearchingMentions)
    }

    // MARK: Answers

    @Test func onlyTheLatestAnswerIsTaken() throws {
        let model = makeModel()
        type("@Ho", in: model)
        let old = try #require(model.mentionPicker?.requestId)
        type("@Hos", in: model)
        let current = try #require(model.mentionPicker?.requestId)
        model.apply(.fileMatches(sessionId: Self.id, requestId: old, items: [FileMatch(path: "old.swift", isDirectory: false)]))
        #expect(model.mentionPicker?.rows.contains { $0.path == "old.swift" } == false)
        model.apply(.fileMatches(sessionId: "s-other", requestId: current, items: [FileMatch(path: "x.swift", isDirectory: false)]))
        #expect(model.mentionPicker?.rows.contains { $0.path == "x.swift" } == false)
        model.apply(.fileMatches(sessionId: Self.id, requestId: current, items: [FileMatch(path: "Hosts.swift", isDirectory: false)]))
        #expect(model.mentionPicker?.rows.first?.path == "Hosts.swift")
        model.closeMentionPicker()
        model.apply(.fileMatches(sessionId: Self.id, requestId: current, items: []))
        #expect(model.mentionPicker == nil)
    }

    /// A new catalog lists its agents in the open picker; another session's changes nothing.
    @Test func aNewCatalogReachesTheOpenPicker() {
        let model = makeModel()
        type("@", in: model)
        model.apply(.sessionCatalog(CommandPaletteTests.catalog([], agents: ["designer"])))
        #expect(model.mentionPicker?.rows.map(\.name) == ["designer"])
        let other = SessionCatalog(sessionId: "s-7f3a", commands: [], agents: ["x"], models: [], modes: [], mcp: [])
        model.apply(.sessionCatalog(other))
        #expect(model.mentionPicker?.rows.map(\.name) == ["designer"])
    }

    // MARK: Opening and closing

    @Test func textWithoutAMentionClosesThePicker() {
        let model = makeModel()
        type("@co", in: model)
        #expect(model.mentionPicker != nil)
        type("@co ", in: model)
        #expect(model.mentionPicker == nil)
        type("@co", in: model)
        model.composerCaretMoved(sessionId: Self.id, text: "@co", caret: nil)
        #expect(model.mentionPicker == nil)
        // Another session's composer, or one not shown, opens nothing.
        model.composerCaretMoved(sessionId: "s-7f3a", text: "@co", caret: 3)
        #expect(model.mentionPicker == nil)
    }

    /// Escape goes through the window's key handling: the picker closes first, the composer
    /// keeps the keyboard, and the picker stays closed until the draft changes.
    @Test func escapeClosesThePickerAndKeepsTheComposer() {
        let model = makeModel()
        model.isComposerFocused = true
        type("@co", in: model)
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(model.mentionPicker == nil)
        #expect(model.isComposerFocused)
        model.composerCaretMoved(sessionId: Self.id, text: "@co", caret: 2)
        #expect(model.mentionPicker == nil)
        type("@cod", in: model)
        #expect(model.mentionPicker != nil)
        // From the editor's Escape too.
        #expect(model.mentionKey(.cancel))
        #expect(model.mentionPicker == nil)
        #expect(model.isComposerFocused)
    }

    /// A session the model doesn't know has no agents or skills to list.
    @Test func anUnknownSessionListsNothingLocal() {
        let model = makeModel()
        #expect(model.agent(of: "s-missing") == .unknown)
        #expect(model.mentionIndex(for: "s-missing").mentions.isEmpty)
    }

    @Test func switchingSessionsClosesThePicker() {
        let model = makeModel()
        type("@co", in: model)
        model.selection.sessionId = "s-7f3a"
        #expect(model.mentionPicker == nil)
        #expect(!model.mentionKey(.down))
    }

    // MARK: Keys

    @Test func arrowsMoveAndWrapWhileThereAreRows() {
        let model = makeModel()
        type("@", in: model)
        #expect(model.mentionKey(.down))
        #expect(model.mentionPicker?.selection == 1)
        #expect(model.mentionKey(.up))
        #expect(model.mentionKey(.up))
        #expect(model.mentionPicker?.selection == 2)
        #expect(!model.mentionKey(.previous))
        #expect(!model.mentionKey(.newline))
        type("@zzz", in: model)
        #expect(!model.mentionKey(.down))
    }

    /// With nothing listed yet, Tab stays in the composer and Return sends as typed.
    @Test func tabWaitsAndReturnSendsWhileNothingIsListed() {
        let model = makeModel()
        type("@zzz", in: model)
        #expect(model.mentionKey(.next))
        #expect(!model.mentionKey(.submit))
        #expect(model.composerDraft(for: Self.id) == "@zzz")
    }

    /// "@", "Host", Tab: one mention in the draft (spec §8a.6, two chords).
    @Test func mentionByPrefixIsTwoChords() throws {
        let model = makeModel()
        type("look at @Host", in: model)
        let requestId = try #require(model.mentionPicker?.requestId)
        model.apply(.fileMatches(sessionId: Self.id, requestId: requestId, items: [FileMatch(path: "Sources/MCHost/", isDirectory: true)]))
        #expect(model.mentionKey(.next))
        #expect(model.composerDraft(for: Self.id) == "look at @Sources/MCHost/ ")
        #expect(model.composerMentions[Self.id] == [Mention(kind: .file, name: "MCHost", path: "Sources/MCHost/")])
        #expect(model.composerCaret?.text == "look at @Sources/MCHost/ ")
        #expect(model.composerCaret?.offset == 25)
        #expect(model.composerCaret?.edit?.replacement == "@Sources/MCHost/ ")
        #expect(model.mentionPicker == nil)
    }

    /// Return accepts mid-text: the rest of the word goes, the caret lands after the space,
    /// and the text after it stays.
    @Test func returnAcceptsInTheMiddleOfTheText() {
        let model = makeModel()
        let before = model.composerCaretRequest
        type("ask @plaXX to check", in: model, caret: 8)
        #expect(model.mentionKey(.submit))
        #expect(model.composerDraft(for: Self.id) == "ask @planner to check")
        #expect(model.composerCaret?.offset == 13)
        #expect(model.composerCaretRequest == before &+ 1)
        #expect(model.isComposerFocused)
    }

    /// A row whose name has hidden characters is refused with a reason; nothing changes.
    @Test func aRowWithHiddenCharactersIsRefused() throws {
        let model = makeModel(catalog: nil)
        type("@inv", in: model)
        let requestId = try #require(model.mentionPicker?.requestId)
        model.apply(.fileMatches(sessionId: Self.id, requestId: requestId, items: [FileMatch(path: "inv\u{202E}gpj.exe", isDirectory: false)]))
        #expect(model.mentionKey(.submit))
        #expect(model.composerDraft(for: Self.id) == "@inv")
        #expect(model.toast?.message == AppModel.hiddenCharactersMessage)
        #expect(!model.acceptMention(at: 0))
    }

    /// The word is found again in the draft as it is at the moment of the key: when it went,
    /// nothing is inserted and the picker closes.
    @Test func acceptingRechecksTheDraft() {
        let model = makeModel()
        type("@pla", in: model)
        // The draft lost its `@word`: the picker goes with it.
        model.setComposerDraft("plain words", for: Self.id)
        #expect(model.mentionPicker == nil)
        #expect(!model.acceptMention())
        #expect(model.composerDraft(for: Self.id) == "plain words")
        // A picker whose word went without the model hearing of it is checked again on accept.
        type("@pla", in: model)
        model.composerDrafts[Self.id] = "plain"
        #expect(!model.acceptMention())
        #expect(model.mentionPicker == nil)
    }

    /// A line break after the `@word` stays: no space is added and none is taken.
    @Test func aLineBreakAfterTheMentionStays() {
        let model = makeModel()
        type("see @pla\nsecond line", in: model, caret: 8)
        #expect(model.mentionKey(.submit))
        #expect(model.composerDraft(for: Self.id) == "see @planner\nsecond line")
        #expect(model.composerCaret?.offset == 12)
        #expect(model.composerCaret?.edit == ComposerCaret.Edit(
            before: "see @pla\nsecond line", location: 4, length: 4, replacement: "@planner"))
        // A tab after it is kept and the caret goes past it.
        type("@pla\tx", in: model, caret: 4)
        #expect(model.acceptMention())
        #expect(model.composerDraft(for: Self.id) == "@planner\tx")
        #expect(model.composerCaret?.offset == 9)
        // Typing on drops the caret request.
        model.setComposerDraft("@planner\txy", for: Self.id)
        #expect(model.composerCaret == nil)
    }

    /// The picker goes when the message is sent, the composer is disabled or loses the
    /// keyboard; Tab and Escape then do what they always do.
    @Test func thePickerClosesWithTheComposer() {
        let model = makeModel()
        model.isComposerFocused = true
        type("@pla", in: model)
        model.sendComposer()
        #expect(model.mentionPicker == nil)
        #expect(!model.mentionKey(.next))

        type("@pla", in: model)
        model.isComposerFocused = false
        #expect(model.mentionPicker == nil)

        model.isComposerFocused = true
        type("@pla", in: model)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.mentionPicker != nil)
        model.apply(.failed("gone"))
        #expect(model.mentionPicker == nil)
        #expect(!model.mentionKey(.next))
        #expect(!model.mentionKey(.cancel))
        #expect(model.mentionDismissedText.isEmpty)
    }

    /// The session's conversation ends: its picker goes.
    @Test func anEndedSessionClosesItsPicker() {
        let model = makeModel()
        type("@pla", in: model)
        model.apply(.event(seq: 10, .snapshot(sessions: Fixtures.sessions.filter { $0.id != Self.id }, pending: [])))
        #expect(model.mentionPicker == nil)
    }

    /// Escape in one session's composer doesn't keep another session's picker shut.
    @Test func escapeIsRememberedPerSession() {
        let model = makeModel()
        type("@pla", in: model)
        #expect(model.mentionKey(.cancel))
        #expect(model.mentionDismissedText[Self.id] == "@pla")
        model.selection.sessionId = "s-7f3a"
        model.setComposerDraft("@pla", for: "s-7f3a")
        model.composerCaretMoved(sessionId: "s-7f3a", text: "@pla", caret: 4)
        #expect(model.mentionPicker?.sessionId == "s-7f3a")
    }

    /// Mentions whose text went are dropped before the cap is checked.
    @Test func absentMentionsMakeRoomForANewOne() {
        let model = makeModel()
        model.composerMentions[Self.id] = (0..<DraftMentions.limit).map { Mention(kind: .agent, name: "gone\($0)", path: nil) }
        type("@pla", in: model)
        #expect(model.acceptMention())
        #expect(model.composerMentions[Self.id] == [Mention(kind: .agent, name: "planner", path: nil)])
    }

    @Test func aClickedRowIsAccepted() {
        let model = makeModel()
        type("@", in: model)
        #expect(model.acceptMention(at: 2))
        #expect(model.composerDraft(for: Self.id) == "@planner ")
    }
}


/// Codex's apps and connectors are listed after its skills (task I3).
@Suite(.timeLimit(.minutes(15))) struct MentionAppsTests {
    @Test func codexListsItsAppsAfterItsSkills() {
        let skill = AgentCommandInfo(name: "lint", summary: "", argumentHint: nil, aliases: [], source: .skill, route: .passthrough, changesUserConfig: false)
        let catalog = SessionCatalog(
            sessionId: "s", commands: [skill], agents: ["planner"], models: [], modes: [], mcp: [], apps: ["linear", "bad name", "Linear"])
        #expect(MentionIndex.mentions(in: catalog, agent: .codex) == [
            Mention(kind: .skill, name: "lint", path: nil), Mention(kind: .app, name: "linear", path: nil),
        ])
        #expect(MentionIndex.mentions(in: catalog, agent: .claude) == [Mention(kind: .agent, name: "planner", path: nil)])
        #expect(SessionCatalogStore.bounded(catalog).apps == ["linear", "bad name", "Linear"])
    }
}


/// U3 re-review: the picker and the host's features across a reconnect.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct MentionReconnectTests {
    let base = MentionModelTests()

    /// Opened while the host could not search, the picker asks for its query once a host
    /// that searches is back: it never says "Searching files…" with nothing asked.
    @Test func aPickerOpenedOfflineAsksOnceTheHostCanSearch() async {
        let sleep = VirtualSleep()
        let model = base.makeModel(sleep: sleep, features: [])
        base.type("@sr", in: model)
        #expect(model.mentionPicker != nil)
        #expect(!model.isSearchingMentions)
        #expect(base.searches.isEmpty)
        model.apply(hostFeatures: [.ping, .structuredSessions])
        #expect(model.isSearchingMentions)
        await base.waitForSleepers(1, sleep)
        sleep.advance(AppModel.mentionDebounce)
        #expect(await until { base.searches.count == 1 })
        guard case .searchFiles(_, "sr", let requestId) = base.searches.first else {
            Issue.record("a search")
            return
        }
        #expect(requestId == model.mentionPicker?.requestId)
        // The same features again ask nothing more.
        model.apply(hostFeatures: [.ping, .structuredSessions])
        #expect(base.searches.count == 1)
    }

    /// Reconnected to an older host (no `structuredSessions`): nothing is asked, and the
    /// picker stops saying it searches.
    @Test func aReconnectToAnOlderHostAsksNothing() async {
        let sleep = VirtualSleep()
        let model = base.makeModel(sleep: sleep)
        model.apply(hostFeatures: [.ping])
        base.type("@sr", in: model)
        #expect(!model.isSearchingMentions)
        #expect(sleep.waiting == 0)
        #expect(base.searches.isEmpty)
    }
}
