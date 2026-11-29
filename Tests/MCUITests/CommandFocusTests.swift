import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The palette and sheet as transients (spec §8a.3–§8a.5): Escape closes them first, focus
/// goes back where it came from, the backdrop outlasts them, a stray ⌘K Return runs
/// nothing, and typed commands keep the draft until they ran.
@MainActor
struct CommandFocusTests {
    static let id = CommandPaletteTests.id
    let sent = SentMessages()

    func makeModel(catalog: SessionCatalog = CommandPaletteTests.claude) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.sessionCatalog(catalog))
        model.selection.area = .sessions
        model.selection.sessionId = Self.id
        model.onSend = { sent.record($0) }
        return model
    }

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
    }

    static let escape = KeyInput(key: KeyEquivalent.escape.character, modifiers: [])

    // MARK: Escape

    @Test func escapeClosesThePaletteThenTheSheetThenTheCard() {
        let model = makeModel()
        model.isComposerFocused = true
        model.togglePalette()
        #expect(model.handle(Self.escape))
        #expect(model.palette == nil && model.isComposerFocused)
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        #expect(model.handle(Self.escape))
        #expect(model.commandArgument == nil && model.isComposerFocused)
        model.isComposerFocused = false
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .done))
        #expect(model.handle(Self.escape))
        #expect(model.commandOutputs.isEmpty)
    }

    // MARK: Focus

    /// A sheet asked with neither the composer focused nor a typed draft gives the keyboard
    /// to nothing in particular when it closes: the composer is not focused for it.
    @Test func aSheetAskedFromOutsideTheComposerLeavesItUnfocused() {
        let model = makeModel()
        #expect(model.perform(KeyIntent.focusConversation, isCommandChord: true))
        #expect(!model.isComposerFocused)
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        #expect(model.commandArgument?.returnTo == FocusReturn.none)
        model.cancelArgument()
        #expect(model.commandArgument == nil && !model.isComposerFocused)
    }

    @Test func closingGivesTheKeyboardBackWhereItWas() {
        let model = makeModel()
        model.setEditing(.search, true)
        let token = model.searchFocusToken
        model.togglePalette()
        #expect(model.palette?.returnTo == .search)
        model.closePalette()
        // Focus returns to search.
        #expect(model.searchFocusToken == token + 1)
        model.setEditing(.search, false)
        model.togglePalette()
        model.closePalette()
        // Search was left: the keyboard is back in the composer, and the palette returns there.
        #expect(model.searchFocusToken == token + 1 && model.isComposerFocused)
    }

    // MARK: Backdrop

    @Test func theBackdropClosesOnAClickAndOutlastsTheExit() async {
        let model = makeModel()
        model.togglePalette()
        #expect(model.commandBackdrop?.lingering == false)
        model.tapBackdrop()
        #expect(model.palette == nil)
        let lingering = model.commandBackdrop
        #expect(lingering?.lingering == true)
        // A click while it lingers lands nowhere.
        model.tapBackdrop()
        #expect(model.palette == nil && model.commandArgument == nil)
        await model.lingerBackdrop(for: .zero)
        #expect(model.commandBackdrop == nil)
        await model.lingerBackdrop(for: .zero)
    }

    @Test func aNewerBackdropOrOneInUseIsNotEnded() async {
        let model = makeModel()
        model.togglePalette()
        let first = model.commandBackdrop!
        // Still in use: nothing to end.
        await model.lingerBackdrop(for: .zero)
        model.endBackdrop(generation: first.generation)
        #expect(model.commandBackdrop == first)
        // A row that asks for details: the palette's backdrop gives way to the sheet's.
        model.setPaletteQuery("add-dir")
        model.choosePaletteRow()
        #expect(model.commandArgument != nil && model.commandBackdrop?.lingering == false)
        model.endBackdrop(generation: first.generation)
        #expect(model.commandBackdrop != nil)
        model.tapBackdrop()
        #expect(model.commandArgument == nil && model.commandBackdrop?.lingering == true)
        await model.lingerBackdrop()
        #expect(model.commandBackdrop == nil)
    }

    /// The palette closing over an open sheet leaves the sheet's backdrop as it was.
    @Test func closingThePaletteOverTheSheetKeepsItsBackdrop() {
        let model = makeModel()
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        model.togglePalette()
        model.closePalette()
        #expect(model.palette == nil && model.commandArgument != nil)
        // Still behind the sheet: it does not linger and fade.
        #expect(model.commandBackdrop?.lingering == false)
    }

    // MARK: Return

    /// ⌘K, Return must never run a command: with no query and the highlight not moved, a
    /// row that runs is not chosen. Moving to it, or typing, chooses it.
    @Test func aStrayReturnRightAfterOpeningRunsNothing() {
        let catalog = CommandPaletteTests.catalog([CommandPaletteTests.command("new", "New conversation", .native(.newConversation))])
        let model = makeModel(catalog: catalog)
        model.togglePalette()
        model.choosePaletteRow()
        #expect(sent.all.isEmpty && model.palette != nil)
        model.movePaletteSelection(by: 1)
        model.choosePaletteRow()
        #expect(commands == [.newConversation])
        // The same for the rows that open the mode and plan surfaces, and for every other
        // row: nothing is highlighted until the user types or moves.
        let surfaces = CommandPaletteTests.catalog([
            CommandPaletteTests.command("mode", "Permission mode", .ui(.mode)),
            CommandPaletteTests.command("plan", "Plan mode", .ui(.plan)),
        ])
        let other = makeModel(catalog: surfaces)
        other.togglePalette()
        #expect(other.palette?.showsHighlight == false)
        other.choosePaletteRow()
        #expect(other.palette != nil && other.composerMenu == nil)
        other.setPaletteQuery("mode")
        #expect(other.palette?.showsHighlight == true)
        other.choosePaletteRow()
        #expect(other.palette == nil)
        model.togglePalette()
        model.setPaletteQuery("new")
        model.choosePaletteRow()
        model.togglePalette()
        // Row 0 is the Agents row; row 1 is the catalog's first.
        model.choosePaletteRow(at: 1)
        #expect(commands == [.newConversation, .newConversation, .newConversation])
    }

    @Test func theHelpRowKeepsThePaletteOpen() {
        let catalog = CommandPaletteTests.catalog([CommandPaletteTests.command("help", "Help", .ui(.help))])
        let model = makeModel(catalog: catalog)
        model.togglePalette()
        model.setPaletteQuery("help")
        model.choosePaletteRow()
        // Its own row and the Agents row.
        #expect(model.palette?.query == "" && model.palette?.rows.count == 2)
    }

    // MARK: Rows

    @Test func theRowsAreBuiltOncePerCatalogAndFollowItsChanges() {
        let model = makeModel()
        let index = model.paletteIndex(for: Self.id)
        model.togglePalette()
        // The session's own rows, then the places to go to (⌘K only).
        #expect(model.palette?.index.rows.prefix(index.rows.count).elementsEqual(index.rows) == true)
        let probe = SanitizeProbe()
        CommandPalette.$probe.withValue(probe) {
            for query in ["c", "co", "con", "cont", "conte", "contex", "context", "x", "", "m"] {
                model.setPaletteQuery(query)
            }
        }
        #expect(probe.count == 0 && sent.all.isEmpty)
        model.setPaletteQuery("zz")
        model.apply(.sessionCatalog(CommandPaletteTests.catalog([CommandPaletteTests.command("zz", "New one")])))
        #expect(model.palette?.rows.map(\.title) == ["/zz"])
        #expect(model.paletteIndex(for: Self.id) != index)
        // Without a catalog, the agent's fallback list.
        #expect(model.paletteIndex(for: "s-21c9") == CommandPalette.fallbackIndex(.codex))
        #expect(model.paletteIndex(for: "s-gone") == CommandPalette.fallbackIndex(.unknown))
        model.rebuildPaletteIndex(for: "s-gone")
    }

    @Test func aLongListSaysHowManyMore() {
        let many = (0..<70).map { CommandPaletteTests.command("cmd\($0)") }
        let model = makeModel(catalog: CommandPaletteTests.catalog(many))
        model.togglePalette()
        // 70 commands and the Agents row.
        #expect(model.palette?.rows.count == PaletteState.rowLimit && model.palette?.hidden == 21)
    }

    @Test func aSessionThatGoesTakesItsPaletteRowsAndAnswers() {
        let model = makeModel()
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .done))
        model.togglePalette()
        let others = Fixtures.sessions.filter { $0.id != Self.id }
        model.apply(.event(seq: 2, .snapshot(sessions: others, pending: [])))
        #expect(model.palette == nil && model.commandBackdrop == nil)
        #expect(model.commandOutputs.isEmpty && model.paletteIndexes.isEmpty)
        model.reconcileCommands(live: [])
    }

    // MARK: Typed commands

    @Test func aTypedArgumentThatFailsOpensTheSheetWithItAndKeepsTheDraft() {
        let model = makeModel()
        model.setComposerDraft("/add-dir ../etc", for: Self.id)
        model.sendComposer()
        #expect(sent.all.isEmpty)
        #expect(model.composerDraft(for: Self.id) == "/add-dir ../etc")
        let request = model.commandArgument
        #expect(request?.text == "../etc" && request?.error == "Enter the folder's absolute path, without “..”.")
        model.cancelArgument()
        #expect(model.composerDraft(for: Self.id) == "/add-dir ../etc" && model.isComposerFocused)
        model.sendComposer()
        model.setArgumentText("/srv/extra")
        model.submitArgument()
        #expect(commands == [.addDirectory(path: "/srv/extra")])
        #expect(model.composerDraft(for: Self.id).isEmpty)
    }

    @Test func theSheetKeepsADraftTheUserChangedMeanwhile() {
        let model = makeModel()
        model.setComposerDraft("/review", for: Self.id)
        model.sendComposer()
        #expect(model.commandArgument?.review == .uncommitted && model.commandArgument?.error == nil)
        model.setComposerDraft("something else", for: Self.id)
        model.submitArgument()
        #expect(commands == [.review(.uncommitted)])
        #expect(model.composerDraft(for: Self.id) == "something else")
    }

    @Test func aTypedReviewOfTheSessionsBranchReviewsTheBranch() {
        let model = makeModel()
        model.git.apply(.gitInfo(GitInfo(
            target: .session(id: Self.id), branch: "feature/login", headSha: "1", upstream: "origin/main", ahead: 0,
            behind: 0, changedFiles: 0, commits: [GitCommit(sha: "a1b2c3d", subject: "s", author: "a", date: Fixtures.now)],
            pullRequest: nil, checks: [], github: .available, githubProblem: nil, worktreePath: nil, keptWorktrees: [],
            problem: nil, refreshedAt: Fixtures.now)))
        #expect(model.knownRefs(for: Self.id) == KnownRefs(
            branches: ["feature/login", "origin/main", "main"], commits: ["a1b2c3d"]))
        model.setComposerDraft("/review main", for: Self.id)
        model.sendComposer()
        model.setComposerDraft("/review a1b2c3d", for: Self.id)
        model.sendComposer()
        #expect(commands == [.review(.baseBranch("main")), .review(.commit("a1b2c3d"))])
        #expect(model.knownRefs(for: "s-other") == .none)
    }

    func modelCatalog(_ sessionId: String) -> SessionCatalog {
        SessionCatalog(
            sessionId: sessionId, commands: CommandPaletteTests.claude.commands
                + [CommandPaletteTests.command("effort", "Effort", .ui(.effort))],
            agents: [], models: AgentFixtures.claudeModels, modes: [], mcp: [])
    }

    /// Mid-turn, a session whose catalog lists no models cannot change it: a typed `/model`
    /// or `/effort` says so and keeps the draft. One whose catalog lists them takes it at
    /// once (task I3). Between turns it applies.
    @Test func aTypedModelChangeMidTurnSaysSoAndKeepsTheDraft() {
        let bare = modelCatalog(Self.id)
        let model = makeModel(catalog: SessionCatalog(
            sessionId: Self.id, commands: bare.commands, agents: [], models: [], modes: [], mcp: []))
        model.apply(.agentInventory(AgentFixtures.both))
        model.apply(.sessionLifecycle(AgentFixtures.lifecycle(Self.id)))
        model.onSend = { self.sent.record($0) }
        model.setComposerDraft("/model sonnet", for: Self.id)
        model.sendComposer()
        #expect(sent.all.isEmpty)
        #expect(model.composerDraft(for: Self.id) == "/model sonnet")
        #expect(model.toast?.message == "The model can change once this turn ends.")
        model.setComposerDraft("/effort low", for: Self.id)
        model.sendComposer()
        #expect(model.composerDraft(for: Self.id) == "/effort low" && sent.all.isEmpty)
        // With the session's own models, the change applies mid-turn.
        model.apply(.sessionCatalog(bare))
        model.setComposerDraft("/model sonnet", for: Self.id)
        model.sendComposer()
        #expect(sent.all.contains { if case .setSessionModel(Self.id, "sonnet", nil) = $0 { true } else { false } })
        // A settled session takes it.
        let settled = "s-e5d2"
        model.apply(.sessionCatalog(modelCatalog(settled)))
        model.apply(.sessionLifecycle(AgentFixtures.lifecycle(settled)))
        model.selection.sessionId = settled
        model.setComposerDraft("/effort low", for: settled)
        model.sendComposer()
        #expect(sent.all.contains(.setSessionModel(sessionId: settled, model: nil, effort: "low")))
        #expect(model.composerDraft(for: settled).isEmpty)
    }

    // MARK: Review sheet keys

    @Test func theReviewTargetMovesByArrowsAndNumbers() {
        let model = makeModel()
        model.perform(.needsArgument(.review), sessionId: Self.id)
        model.moveReviewTarget(by: 1)
        #expect(model.commandArgument?.review == .baseBranch)
        model.moveReviewTarget(by: -2)
        #expect(model.commandArgument?.review == .custom)
        model.chooseReviewTarget(at: 3)
        #expect(model.commandArgument?.review == .commit)
        model.chooseReviewTarget(at: 9)
        #expect(model.commandArgument?.review == .commit)
        model.cancelArgument()
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        model.moveReviewTarget(by: 1)
        model.chooseReviewTarget(at: 2)
        #expect(model.commandArgument?.review == .uncommitted)
    }
}
