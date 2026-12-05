import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The palette and typed commands in the model: filtering never reaches the host, a row's
/// action does what it says, typed native commands are not sent as text, and answers show
/// sanitized (spec §8, §8a, §9).
@MainActor
struct CommandModelTests {
    static let id = CommandPaletteTests.id
    let sent = SentMessages()

    func makeModel(
        catalog: SessionCatalog? = CommandPaletteTests.claude, connected: Bool = true, sessionId: String = id
    ) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        if let catalog {
            model.apply(.sessionCatalog(catalog))
        }
        model.selection.area = .sessions
        model.selection.sessionId = sessionId
        if !connected {
            model.apply(.reconnecting(attempt: 1))
        }
        // Only what the test does: opening the session sends its watch first.
        model.onSend = { sent.record($0) }
        return model
    }

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
    }

    var texts: [String] {
        sent.all.compactMap { if case .sendText(_, let text, _, _, _, _) = $0 { text } else { nil } }
    }

    func choose(_ title: String, in model: AppModel) {
        model.togglePalette()
        model.setPaletteQuery(String(title.dropFirst()))
        let index = model.palette!.rows.firstIndex { $0.title == title }!
        model.choosePaletteRow(at: index)
    }

    // MARK: Palette

    /// Spec §8a: the palette opens at once with its field taking the keyboard, and typing
    /// in it never reaches the host.
    @Test func typingInThePaletteSendsNothing() {
        let model = makeModel()
        model.isComposerFocused = true
        #expect(model.perform(.openPalette))
        #expect(model.palette?.rows.isEmpty == false)
        #expect(model.isEditingText && !model.isComposerFocused && !model.rootTakesKeyboard)
        for query in ["c", "co", "con", "cont", "conte", "contex", "context", "contex", "conte", "cont"] {
            model.setPaletteQuery(query)
        }
        #expect(sent.all.isEmpty)
        #expect(model.palette?.rows.first?.title == "/context")
    }

    @Test func escapeClosesThePaletteAndFocusGoesBack() {
        let model = makeModel()
        model.isComposerFocused = true
        model.togglePalette()
        model.closePalette()
        #expect(model.palette == nil && model.isComposerFocused && !model.isEditingText)
        // Opened from elsewhere, focus is not moved into the composer; ⌘K again closes.
        model.isComposerFocused = false
        model.togglePalette()
        model.togglePalette()
        #expect(model.palette == nil && !model.isComposerFocused)
        model.closePalette()
        #expect(model.palette == nil)
    }

    @Test func outsideASessionThePaletteIsTheSupervisorsAndThePlaces() {
        let model = makeModel()
        model.selection.area = .inbox
        #expect(model.togglePalette())
        #expect(model.palette?.sessionId == nil && model.commandBackdrop?.sessionId == nil)
        #expect(model.palette?.rows.allSatisfy { $0.section == SupervisorPaletteRows.section } == true)
    }

    @Test func arrowsMoveAndWrapAndReturnChoosesTheHighlightedRow() {
        let model = makeModel()
        model.togglePalette()
        let count = model.palette!.rows.count
        model.movePaletteSelection(by: -1)
        #expect(model.palette?.selection == count - 1)
        model.movePaletteSelection(by: 1)
        #expect(model.palette?.selection == 0)
        model.setPaletteQuery("review")
        model.choosePaletteRow()
        #expect(model.commandArgument?.name == .review)
        #expect(model.palette == nil)
        model.choosePaletteRow()
        model.movePaletteSelection(by: 1)
        #expect(sent.all.isEmpty)
    }

    @Test func anEmptyResultTakesNoKeys() {
        let model = makeModel()
        model.togglePalette()
        model.setPaletteQuery("nothing-like-this")
        // Only the row that would ask the Supervisor (A7): nothing else to move to or choose.
        #expect(model.palette?.rows.map(\.title) == ["Ask the Supervisor: nothing-like-this"])
        model.movePaletteSelection(by: 1)
        model.choosePaletteRow(at: 5)
        #expect(model.palette?.selection == 0)
        #expect(sent.all.isEmpty)
        // A query longer than the limit is cut.
        model.setPaletteQuery(String(repeating: "q", count: 1_000))
        #expect(model.palette?.query.count == AppModel.paletteQueryLimit)
    }

    @Test func switchingSessionsClosesThePaletteAndTheSheet() {
        let model = makeModel()
        model.togglePalette()
        model.selection.sessionId = Fixtures.sessions.first { $0.id != Self.id }!.id
        #expect(model.palette == nil && !model.isEditingText)
        model.selection.sessionId = Self.id
        choose("/review", in: model)
        #expect(model.commandArgument != nil)
        model.selection.area = .inbox
        #expect(model.commandArgument == nil && !model.isEditingText)
        // Outside a session ⌘K opens the palette of every area (A7).
        model.togglePalette()
        #expect(model.palette?.sessionId == nil)
    }

    // MARK: Actions

    @Test func passthroughRowsOnlyFillTheComposer() {
        let model = makeModel()
        model.setComposerDraft("/co", for: Self.id)
        let before = model.composerCaretRequest
        choose("/compact", in: model)
        #expect(model.composerDraft(for: Self.id) == "/compact ")
        #expect(model.isComposerFocused)
        #expect(model.composerCaretRequest == before + 1)
        #expect(sent.all.isEmpty)
        // Another draft is kept after the inserted text.
        model.setComposerDraft("keep the decisions", for: Self.id)
        choose("/compact", in: model)
        #expect(model.composerDraft(for: Self.id) == "/compact keep the decisions")
        choose("@code-reviewer", in: model)
        #expect(model.composerDraft(for: Self.id) == "@code-reviewer /compact keep the decisions")
        #expect(sent.all.isEmpty)
    }

    @Test func nativeRowsRunOrOpenAndSurfacesOpen() {
        let model = makeModel()
        // Panel rows open the session panel, which asks the agent.
        choose("/mcp", in: model)
        #expect(model.panels.open == SessionPanels.Target(sessionId: Self.id, panel: .mcp))
        choose("/context", in: model)
        #expect(model.panels.open?.panel == .context)
        #expect(commands == [.mcpList, .context])
        choose("/model", in: model)
        #expect(model.composerMenu == .model)
        choose("/rename", in: model)
        #expect(model.renamingSessionId == Self.id)
        model.cancelRename()
        // A terminal row hands the session to a terminal (this one is working: it asks first).
        choose("/login", in: model)
        #expect(model.terminalAsk?.sessionId == Self.id)
    }

    @Test func everyPanelRowOpensItsPanel() {
        let model = makeModel()
        for panel in SessionPanel.allCases {
            #expect(model.perform(.openPanel(panel), sessionId: Self.id))
            #expect(model.panels.open?.panel == panel)
        }
        #expect(commands == SessionPanel.allCases.map(\.runCommand))
    }

    /// Rewind and fork rows go to the rewind surface: rewinds to the last message of the
    /// user's, a fork from the newest item.
    @Test func rewindRowsGoToTheRewindSurface() {
        let id = Self.settled
        let model = makeModel(sessionId: id)
        #expect(!model.perform(.rewind(.files), sessionId: id))
        #expect(model.toast?.message == AppModel.nothingToRewindMessage)
        model.apply(.timeline(sessionId: id, items: [
            TimelineItem(id: "u1", at: Fixtures.now, kind: .userMessage(text: "Fix it")),
            TimelineItem(id: "a1", at: Fixtures.now, kind: .assistantText(text: "Done")),
        ], reset: true))
        #expect(model.perform(.rewind(.fork), sessionId: id))
        #expect(commands == [.fork(itemId: "a1")])
        #expect(model.perform(.rewind(.conversation), sessionId: id))
        #expect(model.rewind?.itemId == "u1" && model.rewind?.kind == .conversation)
        model.cancelRewind()
        #expect(model.perform(.rewind(.files), sessionId: id))
        #expect(commands.last == .rewindFiles(itemId: "u1", dryRun: true))
    }

    @Test func aCommandIsNeverQueuedWhileTheLinkIsDown() {
        let model = makeModel(connected: false)
        #expect(!model.runSessionCommand(.context, sessionId: Self.id))
        #expect(model.toast?.kind == .error)
        #expect(!model.runSessionCommand(.context, sessionId: "s-gone"))
        #expect(sent.all.isEmpty)
    }

    /// A settled session (the model menu applies only between turns).
    static let settled = "s-e5d2"

    @Test func surfacesTakeTheirArgument() {
        let models = [AgentModelOption(id: "claude-opus", label: "Opus", efforts: ["low", "high"], defaultEffort: "low")]
        let catalog = SessionCatalog(
            sessionId: Self.settled, commands: CommandPaletteTests.claude.commands, agents: [], models: models,
            modes: [.rules, .plan, .acceptEdits], mcp: [])
        let model = makeModel(catalog: catalog, sessionId: Self.settled)
        let id = Self.settled
        #expect(model.perform(.show(.model, argument: "opus"), sessionId: id))
        #expect(sent.all.last == .setSessionModel(sessionId: id, model: "claude-opus", effort: nil))
        #expect(model.perform(.show(.mode, argument: "plan"), sessionId: id))
        #expect(sent.all.last == .setSessionMode(sessionId: id, mode: .plan, proof: nil))
        model.perform(.show(.mode, argument: nil), sessionId: id)
        #expect(sent.all.last == .setSessionMode(sessionId: id, mode: .acceptEdits, proof: nil))
        model.perform(.show(.plan, argument: nil), sessionId: id)
        #expect(sent.all.last == .setSessionMode(sessionId: id, mode: .plan, proof: nil))
        model.perform(.show(.effort, argument: "nope"), sessionId: id)
        #expect(model.composerMenu == .effort)
        model.perform(.show(.rename, argument: "Fix login"), sessionId: id)
        #expect(sent.all.contains(.renameSession(sessionId: id, title: "Fix login")))
    }

    @Test func effortHelpResumeAndEndOpenTheirSurfaces() {
        let model = makeModel()
        model.perform(.show(.effort, argument: "high"), sessionId: Self.id)
        model.perform(.show(.help, argument: nil), sessionId: Self.id)
        #expect(model.palette != nil)
        model.closePalette()
        model.perform(.show(.endSession, argument: nil), sessionId: Self.id)
        #expect(model.endingSessionId == Self.id)
        model.cancelEnd()
        model.perform(.show(.resume, argument: nil), sessionId: Self.id)
        #expect(model.isComposingSession)
    }

    @Test func reviewOpensAndTheSurfacesWithoutASheetSayWhereTheyAre() {
        let model = makeModel()
        #expect(model.perform(.show(.review, argument: nil), sessionId: Self.id))
        #expect(model.review?.sessionId == Self.id)
        model.closeReview()
        // Mention puts `@` in the composer, where the picker opens on it.
        #expect(model.perform(.show(.mention, argument: nil), sessionId: Self.id))
        #expect(model.composerDraft(for: Self.id) == "@")
        // Background work opens the Agents view (U11); asked again while it is open, it stays.
        #expect(model.perform(.show(.background, argument: nil), sessionId: Self.id))
        #expect(model.agentsView.open?.sessionId == Self.id)
        #expect(model.perform(.show(.background, argument: nil), sessionId: Self.id))
        #expect(model.agentsView.open?.sessionId == Self.id)
    }

    @Test func surfacesActOnlyOnTheShownSession() {
        let model = makeModel()
        #expect(!model.perform(.show(.model, argument: nil), sessionId: "s-other"))
        #expect(!model.perform(.show(.unknown, argument: nil), sessionId: Self.id))
        #expect(model.composerMenu == nil)
    }

    // MARK: Typed commands

    @Test func returnOnATypedNativeCommandRunsItAndNeverSendsText() {
        let model = makeModel()
        model.setComposerDraft("/add-dir /srv/extra", for: Self.id)
        model.sendComposer()
        #expect(commands == [.addDirectory(path: "/srv/extra")])
        #expect(texts.isEmpty)
        #expect(model.composerDraft(for: Self.id).isEmpty)
        // A panel command is not sent as text either: it opens the panel.
        model.setComposerDraft("/context", for: Self.id)
        model.sendComposer()
        #expect(texts.isEmpty && model.panels.open?.panel == .context && model.composerDraft(for: Self.id).isEmpty)
        // An agent's own command and plain text are sent as typed.
        model.setComposerDraft("/compact keep it", for: Self.id)
        model.sendComposer()
        model.setComposerDraft("/nonsense", for: Self.id)
        model.sendComposer()
        #expect(texts == ["/compact keep it", "/nonsense"])
    }

    @Test func aTypedCommandOctopodCannotRunIsRefusedAndKept() {
        let catalog = CommandPaletteTests.catalog([CommandPaletteTests.command("stop", "Stop a task", .native(.stopTask))])
        let model = makeModel(catalog: catalog)
        model.setComposerDraft("/stop", for: Self.id)
        model.sendComposer()
        #expect(sent.all.isEmpty)
        #expect(model.composerDraft(for: Self.id) == "/stop")
        #expect(model.toast?.message == "Octopod can't run /stop from the composer.")
        // A rewind with no message to go back to keeps its draft too.
        model.apply(.sessionCatalog(CommandPaletteTests.claude))
        model.setComposerDraft("/rewind", for: Self.id)
        model.sendComposer()
        #expect(model.composerDraft(for: Self.id) == "/rewind" && model.toast?.message == AppModel.nothingToRewindMessage)
    }

    @Test func aTypedCommandThatCouldNotGoKeepsTheDraft() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.setComposerDraft("/add-dir /srv/extra", for: Self.id)
        model.sendComposer()
        #expect(sent.all.isEmpty)
        #expect(model.composerDraft(for: Self.id) == "/add-dir /srv/extra")
    }

    // MARK: Argument sheet

    @Test func aRowThatNeedsAnArgumentAsksThenRuns() {
        let model = makeModel()
        model.isComposerFocused = true
        choose("/add-dir", in: model)
        #expect(model.commandArgument?.name == .addDirectory)
        #expect(model.isEditingText && !model.isComposerFocused)
        model.setArgumentText("../etc")
        model.submitArgument()
        #expect(model.commandArgument?.error == "Enter the folder's absolute path, without “..”.")
        #expect(sent.all.isEmpty)
        model.setArgumentText("/srv/extra")
        #expect(model.commandArgument?.error == nil)
        model.submitArgument()
        #expect(commands == [.addDirectory(path: "/srv/extra")])
        #expect(model.commandArgument == nil && model.isComposerFocused && !model.isEditingText)
    }

    @Test func aReviewAsksForItsTarget() {
        let model = makeModel()
        choose("/review", in: model)
        model.chooseReviewTarget(.baseBranch)
        model.setArgumentText("-main")
        model.submitArgument()
        #expect(model.commandArgument?.error == "Enter one name, not starting with “-”.")
        model.setArgumentText("main")
        model.submitArgument()
        #expect(commands == [.review(.baseBranch("main"))])
        choose("/review", in: model)
        model.submitArgument()
        #expect(commands.last == .review(.uncommitted))
        model.perform(.needsArgument(.goal), sessionId: Self.id)
        model.submitArgument()
        #expect(model.commandArgument?.error == "Enter one line of text.")
        model.setArgumentText(String(repeating: "x", count: 5_000))
        #expect(model.commandArgument?.text.count == CommandArgument.maxBytes + 1)
        model.cancelArgument()
        #expect(model.commandArgument == nil && !model.isEditingText)
    }

    @Test func aSheetThatCouldNotSendStaysOpen() {
        let model = makeModel()
        choose("/review", in: model)
        model.apply(.reconnecting(attempt: 1))
        model.submitArgument()
        #expect(model.commandArgument != nil)
        #expect(sent.all.isEmpty)
    }

    @Test func sheetIntentsWithoutASheetDoNothing() {
        let model = makeModel()
        model.setArgumentText("x")
        model.chooseReviewTarget(.commit)
        model.submitArgument()
        model.cancelArgument()
        model.setPaletteQuery("x")
        #expect(model.commandArgument == nil && model.palette == nil && sent.all.isEmpty)
    }

    // MARK: Answers

    @Test func anAnswerShowsSanitizedForItsSessionOnly() {
        let model = makeModel()
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .text("ok\u{1B}[31m red")))
        model.apply(.commandOutput(sessionId: "s-gone", command: .review, output: .done))
        #expect(model.commandOutputs.count == 1)
        #expect(model.commandOutputs[Self.id]?.content == .text("ok red"))
        #expect(model.commandOutputs[Self.id]?.title == "Review")
        model.dismissCommandOutput(sessionId: Self.id)
        #expect(model.commandOutputs.isEmpty)
    }

    /// File matches are for the `@` picker (a later task): they change nothing here yet.
    @Test func fileMatchesLeaveTheCommandStateAlone() {
        let model = makeModel()
        model.apply(.fileMatches(sessionId: Self.id, requestId: UUID(), items: [FileMatch(path: "a.swift", isDirectory: false)]))
        #expect(model.commandOutputs.isEmpty && model.palette == nil && sent.all.isEmpty)
    }

    /// What a panel, the rewind, a sign-in or a toast takes is not a card; the rest is.
    @Test func onlyAnswersNothingElseTakesBecomeCards() {
        let model = makeModel()
        let preview = CommandOutput.rewindPreview(files: ["a.swift"], added: 3, removed: 1)
        model.apply(.commandOutput(sessionId: Self.id, command: .rewindFiles, output: preview))
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: preview))
        model.apply(.commandOutput(sessionId: Self.id, command: .context, output: .text("12%")))
        model.apply(.commandOutput(sessionId: Self.id, command: .stopTask, output: .done))
        model.apply(.commandOutput(sessionId: Self.id, command: .fork, output: .forked(conversationId: "c")))
        #expect(model.commandOutputs.isEmpty)
        model.apply(.commandOutput(sessionId: Self.id, command: .export, output: .openURL("https://example.com/e")))
        #expect(model.commandOutputs[Self.id]?.content == .link(text: "https://example.com/e", url: URL(string: "https://example.com/e")))
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .forked(conversationId: "c")))
        #expect(model.commandOutputs[Self.id]?.content == .done("Forked into a new conversation."))
        model.apply(.commandOutput(sessionId: Self.id, command: .compact, output: .done))
        #expect(model.commandOutputs[Self.id]?.content == .done("Done."))
        #expect(ShownCommandOutput(command: .review, output: preview).content == .done("The command ran."))
    }

    @Test func eachAnswerIsANewCardWithItsOwnId() {
        let model = makeModel()
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .done))
        let first = model.commandOutputs[Self.id]?.id
        model.apply(.commandOutput(sessionId: Self.id, command: .review, output: .done))
        let second = model.commandOutputs[Self.id]?.id
        #expect(first != nil && second != nil && first != second)
        #expect(model.commandOutputs[Self.id] == model.commandOutputs[Self.id])
    }

}

/// A command's answer is the agent's text: cut and sanitized once, when it arrives.
struct ShownCommandOutputTests {
    typealias L = ShownCommandOutput.Limits

    func content(_ output: CommandOutput, _ command: SessionCommand.Name = .context) -> ShownCommandOutput.Content {
        ShownCommandOutput(command: command, output: output).content
    }

    @Test func plainAnswersSayWhatHappened() {
        #expect(content(.done) == .done("Done."))
        #expect(content(.unknown) == .done("The command ran."))
        #expect(content(.forked(conversationId: "c-1")) == .done("Forked into a new conversation."))
    }

    @Test func textKeepsItsLinesAndLosesEscapes() {
        #expect(content(.text("one\n\u{1B}[2Jtwo\u{202E}\n🙂 e\u{301}")) == .text("one\ntwo\n🙂 e\u{301}"))
        guard case .text(let long) = content(.text(String(repeating: "line\n", count: 10_000))) else {
            Issue.record("not text")
            return
        }
        #expect(long.count <= L.text + 1)
    }

    @Test func tablesAreCut() {
        let rows = (0..<(L.rows + 5)).map { _ in (0..<(L.columns + 3)).map { _ in "cell\u{1B}[1m" } }
        guard case .table(let title, let shown, let hidden) = content(.table(title: "T\u{0007}", rows: rows)) else {
            Issue.record("not a table")
            return
        }
        #expect(title == "T")
        #expect(shown.count == L.rows && shown.allSatisfy { $0.count == L.columns })
        #expect(shown[0][0] == "cell")
        #expect(hidden == 5)
    }

    @Test func mcpServersAreLabelledAndCut() {
        let states: [McpServerInfo.State] = [.connected, .pending, .failed, .needsAuth, .disabled, .unknown]
        let servers = states.map { McpServerInfo(name: "s\u{1B}", state: $0, toolCount: -3) }
        guard case .mcp(let rows) = content(.mcp(servers)) else {
            Issue.record("not mcp")
            return
        }
        #expect(rows.map(\.state) == ["Connected", "Connecting", "Failed", "Needs sign-in", "Off", "Unknown"])
        #expect(rows.allSatisfy { $0.name == "s" && $0.tools == 0 })
        let many = (0..<500).map { McpServerInfo(name: "m\($0)", state: .connected, toolCount: nil) }
        guard case .mcp(let cut) = content(.mcp(many)) else { return }
        #expect(cut.count == L.servers)
    }

    @Test func onlyACleanHttpLinkCanBeOpened() {
        #expect(content(.openURL("https://example.com/x")) == .link(text: "https://example.com/x", url: URL(string: "https://example.com/x")))
        #expect(content(.openURL("HTTP://example.com")) == .link(text: "HTTP://example.com", url: URL(string: "HTTP://example.com")))
        // A user name before the host can make one site read as another.
        for userinfo in ["https://bank.example@evil.example/x", "https://user:pass@example.com/"] {
            guard case .link(_, let url) = content(.openURL(userinfo)) else { Issue.record("not a link"); continue }
            #expect(url == nil, "\(userinfo)")
        }
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "http://", "https://exa mple.com", "ssh://example.com", ""] {
            guard case .link(_, let url) = content(.openURL(bad)) else { Issue.record("not a link"); continue }
            #expect(url == nil, "\(bad)")
        }
        // Hidden characters are shown removed, and such a link is not opened.
        #expect(content(.openURL("https://example.com/\u{202E}gpj.exe")) == .link(text: "https://example.com/gpj.exe", url: nil))
        let long = "https://example.com/" + String(repeating: "a", count: L.url)
        guard case .link(_, let url) = content(.openURL(long)) else { return }
        #expect(url == nil)
    }

    @Test func eachCommandHasATitle() {
        let titles: [SessionCommand.Name: String] = [
            .context: "Context", .usage: "Usage and limits", .status: "Session info", .memoryMode: "Session info",
            .mcpList: "MCP servers", .mcpLogin: "MCP servers", .permissionRules: "Permission rules", .hooks: "Hooks",
            .memoryFiles: "Memory files", .rewindFiles: "Command", .export: "Export", .review: "Review",
            .compact: "Command",
        ]
        for (name, title) in titles {
            #expect(ShownCommandOutput(command: name, output: .done).title == title)
        }
    }
}

/// Spec §8a.3: ⌘K also lists the other sessions and the projects, and goes to them.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct PalettePlacesTests {
    let base = CommandModelTests()

    @Test func thePaletteListsOtherSessionsAndProjectsAndGoesThere() throws {
        let model = base.makeModel()
        model.apply(.projects([ProjectInfo(name: "demo", path: "/p/demo")]))
        model.togglePalette()
        let state = try #require(model.palette)
        let sessions = state.index.rows.filter { $0.section == CommandPalette.Section.sessions }
        #expect(!sessions.isEmpty)
        #expect(!sessions.contains { $0.action == .openSession(CommandModelTests.id) })
        #expect(sessions.allSatisfy { $0.title.hasPrefix(CommandPalette.placeMark) })
        let project = try #require(state.index.rows.first { $0.section == CommandPalette.Section.projects })
        #expect(project.action == .openProject("/p/demo"))
        // Typing a session's name finds it; choosing it shows that session.
        let other = try #require(sessions.first)
        model.setPaletteQuery(String(other.title.dropFirst()))
        let index = try #require(model.palette?.rows.firstIndex { $0.id == other.id })
        model.choosePaletteRow(at: index)
        guard case .openSession(let target) = other.action else { return }
        #expect(model.selection.sessionId == target)
        #expect(model.palette == nil)
        // A project row opens its page.
        #expect(model.perform(.openProject("/p/demo"), sessionId: target))
        #expect(model.selection.projectPath == "/p/demo")
    }
}
