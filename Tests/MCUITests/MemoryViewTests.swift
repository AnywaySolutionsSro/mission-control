import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A7: the memory view (spec §9): every note, filtered here by kind and scope; Return confirms
/// a note marked "check"; edits and deletes go by id, once, to a host that serves them; "Copy
/// as Markdown" holds every note and no ids.
@MainActor
struct MemoryViewTests {
    typealias P = SupervisorPageFixtures
    typealias A = AssistantFixtures

    func memoryPage(features: Set<HostFeature> = P.features) -> (AppModel, SentMessages) {
        let (model, sent) = P.page(features: features)
        model.chooseSupervisorTab(.memory)
        model.openMemory()
        return (model, sent)
    }

    @Test func aStaleNoteShowsCheckAndReturnConfirmsIt() throws {
        let (model, sent) = memoryPage()
        let note = try #require(model.memoryNotes.first { $0.id == P.notes[2].id })
        #expect(note.isStale && !model.memoryNotes[0].isStale)
        model.takeMemory(row: note.id)
        sent.clear()
        #expect(model.memoryKey(.return) && model.memoryKey(.return))
        #expect(sent.all == [.confirmNote(id: note.id)])
        #expect(MemoryRow.state(note, in: model.supervisorPage.memory) == "Confirming…")
        // A list in which the note is unchanged leaves it waiting; one with it confirmed settles it.
        model.apply(.memoryNotes(notes: P.notes, more: 0))
        #expect(model.supervisorPage.memory.confirming == [note.id])
        let stale = P.notes[2]
        let confirmed = SupervisorNote(
            id: stale.id, projectPath: stale.projectPath, text: stale.text, createdAt: stale.createdAt, kind: stale.kind,
            scope: stale.scope, confirmedAt: Fixtures.now)
        model.apply(.memoryNotes(notes: P.notes.map { $0.id == stale.id ? confirmed : $0 }, more: 0))
        #expect(model.supervisorPage.memory.confirming.isEmpty)
        #expect(model.memoryNotes.first { $0.id == stale.id }?.isStale == false)
        model.apply(.memoryNotes(notes: P.notes, more: 0))
        #expect(MemoryRow.hint(note) == "↩ confirm · E edit · ⌫ delete")
        #expect(MemoryRow.staleHelp(note).hasPrefix("Not confirmed since "))
        // Return on a fresh note edits it instead.
        model.takeMemory(row: P.notes[0].id)
        #expect(model.memoryKey(.return))
        #expect(model.supervisorPage.memory.editor?.noteId == P.notes[0].id)
        #expect(MemoryRow.hint(model.memoryNotes[0]) == "↩ edit · ⌫ delete")
    }

    @Test func memoryFiltersByKindAndScopeLocally() {
        let (model, sent) = memoryPage()
        sent.clear()
        let memory = model.supervisorPage.memory
        #expect(model.shownMemoryNotes.count == 5)
        memory.kindFilter = .decision
        #expect(model.shownMemoryNotes.map(\.id) == [P.notes[1].id, P.notes[4].id])
        memory.scopeFilter = .global
        #expect(model.shownMemoryNotes.map(\.id) == [P.notes[1].id])
        memory.kindFilter = nil
        memory.scopeFilter = .project(P.otherProject)
        #expect(model.shownMemoryNotes.map(\.text) == ["The site deploys from main"])
        #expect(MemoryStore.projects(in: model.memoryNotes).map(\.name) == ["mission-control", "website"])
        #expect(sent.all.isEmpty)
        let filters = MemoryFilters(model: model, projects: MemoryStore.projects(in: model.memoryNotes))
        filters.setKind(.fact)
        filters.setScope(.all)
        #expect(model.shownMemoryNotes.map(\.id) == [P.notes[2].id, P.notes[3].id])
        #expect(MemoryFilters.kindTitle(nil) == "All kinds" && MemoryFilters.kindTitle(.preference) == "Preference")
        #expect(MemoryFilters.scopeTitle(.all, projects: []) == "Every scope")
        #expect(MemoryFilters.scopeTitle(.global, projects: []) == "Global")
        #expect(MemoryFilters.scopeTitle(.project(P.otherProject), projects: []) == "website")
        filters.setKind(.preference)
        #expect(MemoryView.quietText(model, all: model.memoryNotes, shown: []) == MemoryView.noMatchText)
    }

    @Test func copyAsMarkdownHoldsEveryNoteAndNoIds() {
        let (model, _) = memoryPage()
        model.supervisorPage.memory.kindFilter = .preference
        let markdown = model.memoryMarkdown
        for note in P.notes {
            #expect(markdown.contains(note.text))
            #expect(!markdown.contains(note.id.uuidString) && !markdown.lowercased().contains(note.id.uuidString.lowercased()))
        }
        #expect(markdown.hasPrefix("# Memory\n\n## Global\n- Preference: Prefer small commits, one concern each\n"))
        #expect(markdown.contains("- Decision: We chose in-stream MCP (because: no socket is exposed)"))
        #expect(markdown.contains("## mission-control\n- Fact: Release notes go in docs/RELEASING.md"))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("octopod-tests-memory"))
        MemoryView(model: model, pasteboard: SuggestionPasteboard(pasteboard: pasteboard)).copy()
        #expect(pasteboard.string(forType: .string) == markdown)
        #expect(model.toast?.message == MemoryView.copiedMessage)
        pasteboard.releaseGlobally()
    }

    @Test func aDeleteGoesByIdOnceAfterItsUndo() throws {
        let (model, sent) = memoryPage()
        let global = try #require(model.memoryNotes.first)
        let project = try #require(model.memoryNotes.first { $0.projectPath != nil })
        model.takeMemory(row: global.id)
        sent.clear()
        #expect(model.memoryKey(.delete))
        #expect(!model.shownMemoryNotes.contains(global) && sent.all.isEmpty)
        // Undo brings it back, nothing sent.
        model.undoToast()
        #expect(model.shownMemoryNotes.contains(global) && sent.all.isEmpty)
        model.deleteNote(global)
        model.flushHeldAction()
        #expect(sent.all == [.deleteSupervisorNote(projectPath: "", id: global.id)])
        // Again while the first waits: nothing more.
        model.deleteNote(global)
        model.sendNoteDeletion(global)
        #expect(sent.all.count == 1)
        #expect(MemoryRow.state(global, in: model.supervisorPage.memory) == "Deleting…")
        // A refusal frees it; the host's list without it settles it.
        model.apply(.failure(HostError(
            .refused, message: "unknown note", subject: ClientMessage.deleteSupervisorNote(projectPath: "", id: global.id).errorSubject)))
        #expect(!model.supervisorPage.memory.deleting.contains(global.id))
        model.deleteNote(project)
        model.flushHeldAction()
        #expect(sent.all.last == .deleteSupervisorNote(projectPath: P.notes[3].projectPath, id: project.id))
        model.apply(.memoryNotes(notes: P.notes.filter { $0.id != project.id }, more: 0))
        #expect(model.supervisorPage.memory.deleting.isEmpty)
        // Offline when the toast goes: the note stays and it says so.
        model.deleteNote(global)
        model.apply(.reconnecting(attempt: 1))
        model.flushHeldAction()
        #expect(model.toast?.message == AppModel.noteNotDeletedMessage)
        #expect(!model.supervisorPage.memory.hidden.contains(global.id))
    }

    @Test func anEditIsSentOnceAndEscapeKeepsTheNote() throws {
        let (model, sent) = memoryPage()
        let note = model.memoryNotes[0]
        model.takeMemory(row: note.id)
        sent.clear()
        #expect(model.memoryKey(.character("e")))
        model.updateNoteEditor("  " + note.text + "  ")
        model.commitNoteEditor()
        // Unchanged once trimmed: nothing sent.
        #expect(sent.all.isEmpty && model.supervisorPage.memory.editor == nil && model.supervisorPage.memory.hasKeyboard)
        model.beginEditNote(note)
        // A long paste is cut to one byte past the limit (so it is refused for its length), never dropped.
        model.updateNoteEditor(String(repeating: "é", count: SupervisorNoteLimits.maxBytes * 3))
        #expect(model.supervisorPage.memory.editor?.text == String(repeating: "é", count: (SupervisorNoteLimits.maxBytes + 1) / 2))
        #expect(AppModel.cut("abc", bytes: 10) == "abc")
        model.updateNoteEditor(String(repeating: "x", count: SupervisorNoteLimits.maxBytes + 1))
        model.commitNoteEditor()
        #expect(model.supervisorPage.memory.editor != nil && sent.all.isEmpty)
        model.updateNoteEditor("Prefer small commits")
        model.commitNoteEditor()
        #expect(sent.all == [.editNote(id: note.id, text: "Prefer small commits")])
        #expect(MemoryRow.state(note, in: model.supervisorPage.memory) == "Saving…")
        model.beginEditNote(note)
        #expect(model.supervisorPage.memory.editor == nil)
        model.apply(.failure(HostError(.refused, message: "x", subject: ClientMessage.editNote(id: note.id, text: "").errorSubject)))
        model.beginEditNote(note)
        model.updateNoteEditor("Something else")
        model.cancelNoteEditor()
        #expect(model.supervisorPage.memory.editor == nil && model.supervisorPage.memory.selection == note.id)
        #expect(sent.all.count == 1)
        // A note drawn with something hidden is never edited from its text.
        model.commitNoteEditor()
        #expect(sent.all.count == 1)
        let hidden = MemoryNoteModel(P.note(8, "Tabs\u{200B} not spaces"), now: Fixtures.now)
        #expect(!hidden.intact)
        model.beginEditNote(hidden)
        #expect(model.supervisorPage.memory.editor == nil)
        #expect(NoteEditorField.hint == "↩ save · esc keep as it was")
    }

    @Test func notesOfTwoProjectsWithOneNameStayApartAndOnlyChangedNotesSettle() throws {
        let twin = "/Users/me/other/mission-control"
        let notes = [P.note(1, "Ours", project: A.path), P.note(2, "Theirs", project: twin), P.note(3, "Also ours", project: A.path)]
        let (model, sent) = memoryPage()
        model.apply(.memoryNotes(notes: notes, more: 0))
        #expect(model.memoryMarkdown == "# Memory\n\n## mission-control\n- Fact: Ours\n- Fact: Also ours\n\n## mission-control\n- Fact: Theirs\n")
        #expect(MemoryStore.projects(in: model.memoryNotes).map(\.path) == [A.path, twin])
        // Two notes wait: an edit of the first and a delete of the second. A list that changes
        // only the first settles only it.
        let first = model.memoryNotes[0]
        let second = model.memoryNotes[1]
        model.beginEditNote(first)
        model.updateNoteEditor("Ours, edited")
        model.commitNoteEditor()
        model.deleteNote(second)
        model.flushHeldAction()
        #expect(model.supervisorPage.memory.saving == [first.id] && model.supervisorPage.memory.deleting == [second.id])
        let edited = SupervisorNote(
            id: notes[0].id, projectPath: A.path, text: "Ours, edited", createdAt: notes[0].createdAt, kind: .fact, scope: .project,
            confirmedAt: Fixtures.now)
        model.apply(.memoryNotes(notes: [edited] + notes.dropFirst(), more: 0))
        #expect(model.supervisorPage.memory.saving.isEmpty && model.supervisorPage.memory.deleting == [second.id])
        model.apply(.memoryNotes(notes: [edited, notes[2]], more: 0))
        #expect(model.supervisorPage.memory.deleting.isEmpty)
        #expect(sent.all.contains(.deleteSupervisorNote(projectPath: twin, id: second.id)))
    }

    @Test func theListsKeysMoveAndLeave() {
        let (model, _) = memoryPage()
        model.takeMemory()
        #expect(model.memoryKey(.character("j")))
        #expect(model.supervisorPage.memory.selection == model.shownMemoryNotes[0].id)
        #expect(model.memoryKey(.character("k")))
        #expect(model.supervisorPage.memory.selection == model.shownMemoryNotes.last?.id)
        #expect(!model.memoryKey(.character("q")))
        #expect(!model.memoryKey(KeyInput(key: "e", modifiers: .command)))
        let blur = model.blurToken
        #expect(model.memoryKey(.escape))
        #expect(!model.supervisorPage.memory.hasKeyboard && model.blurToken == blur + 1)
        // Return, `e` and ⌫ with no row do nothing.
        model.supervisorPage.memory.selection = nil
        #expect(model.memoryKey(.return) && model.memoryKey(.character("e")) && model.memoryKey(.delete))
        #expect(model.supervisorPage.memory.editor == nil && model.supervisorPage.memory.hidden.isEmpty)
    }

    @Test func theListIsAskedForOnceAndOnlyOfAHostThatServesIt() {
        let (model, sent) = memoryPage()
        #expect(sent.all.filter { $0 == .openMemory }.count == 1)
        model.openMemory()
        #expect(sent.all.filter { $0 == .openMemory }.count == 1)
        model.closeMemory()
        #expect(!sent.all.contains(.closeMemory))
        model.closeMemory()
        #expect(sent.all.last == .closeMemory && !model.supervisorPage.memory.hasLoaded)
        model.closeMemory()
        // Offline: asked when the link is back.
        model.apply(.reconnecting(attempt: 1))
        model.openMemory()
        #expect(sent.all.filter { $0 == .openMemory }.count == 1)
        model.apply(.connected)
        #expect(sent.all.filter { $0 == .openMemory }.count == 2)
        // A host without the list: the global notes the thread brought, read-only filters still work.
        let (older, olderSent) = memoryPage(features: [.supervisorAssistant])
        #expect(!olderSent.all.contains(.openMemory))
        #expect(older.memoryNotes.map(\.id) == P.notes.filter { $0.projectPath.isEmpty }.map(\.id))
        #expect(MemoryView.quietText(older, all: older.memoryNotes, shown: older.memoryNotes) == nil)
        // Without the assistant nothing is changed or asked.
        let (none, noneSent) = memoryPage(features: [])
        noneSent.clear()
        let note = MemoryNoteModel(P.notes[2], now: Fixtures.now)
        none.confirmNote(note)
        none.beginEditNote(note)
        none.deleteNote(note)
        #expect(noneSent.all.isEmpty && none.supervisorPage.memory.editor == nil && !none.canEditMemory)
        #expect(MemoryView.quietText(none, all: [], shown: []) == MemoryView.emptyText)
    }

    @Test func aLongListSaysHowManyAreLeftOut() {
        let (model, _) = memoryPage()
        #expect(MemoryView.quietText(model, all: model.memoryNotes, shown: model.memoryNotes) == nil)
        model.closeMemory()
        model.openMemory()
        #expect(MemoryView.quietText(model, all: [], shown: []) == MemoryView.loadingText)
        let many = (0..<(MemoryStore.maxNotes + 3)).map { P.note($0, "Note \($0)") }
        model.apply(.memoryNotes(notes: many + [many[0]], more: 7))
        #expect(model.memoryNotes.count == MemoryStore.maxNotes && model.supervisorPage.memory.more == 11)
        #expect(MemoryView.moreText(1) == "1 more note is not listed." && MemoryView.moreText(11) == "11 more notes are not listed.")
        // The link went: what waited is dropped.
        model.supervisorPage.memory.confirming.insert(many[0].id)
        model.supervisorPage.memory.editor = NoteEditor(noteId: many[0].id, text: "x")
        model.apply(.reconnecting(attempt: 1))
        #expect(model.supervisorPage.memory.confirming.isEmpty && model.supervisorPage.memory.editor == nil)
    }

    @Test func theMemoryViewIsDrawn() {
        let (model, _) = memoryPage()
        model.takeMemory(row: P.notes[2].id)
        let view = Canvas(alignment: .top) { PageCard { MemoryView(model: model) }.frame(width: 520) }
        assertAppearances(of: view, size: CGSize(width: 580, height: 620), named: "memory-view")
        model.supervisorPage.memory.confirming.insert(P.notes[2].id)
        model.beginEditNote(model.memoryNotes[0])
        model.supervisorPage.memory.kindFilter = .preference
        assertAppearances(of: view, size: CGSize(width: 580, height: 260), named: "memory-view-editing")
        let empty = P.page(notes: []).0
        empty.chooseSupervisorTab(.memory)
        assertAppearances(
            of: Canvas(alignment: .top) { PageCard { MemoryView(model: empty) }.frame(width: 520) }, size: CGSize(width: 580, height: 180),
            named: "memory-view-empty")
        // The list's keys reach the model; a key that is not the list's is left alone.
        let list = MemoryView(model: model)
        model.supervisorPage.memory.kindFilter = nil
        model.takeMemory(row: model.memoryNotes[0].id)
        #expect(list.handle(FakeKeyPress(key: "j", modifiers: [])) == .handled)
        #expect(model.supervisorPage.memory.selection == model.memoryNotes[1].id)
        #expect(list.handle(FakeKeyPress(key: "q", modifiers: [])) == .ignored)
        let row = MemoryRow(model: model, note: model.memoryNotes[1], isSelected: true, onTap: { model.takeMemory(row: $0) })
        row.tap()
        #expect(model.supervisorPage.memory.selection == model.memoryNotes[1].id)
        #expect(MemoryRow.tone(.fact) == .neutral && MemoryRow.tone(.preference) == .teal && MemoryRow.tone(.decision) == .violet)
        #expect(MemoryRow.day(Fixtures.now) == MemoryRow.day(Fixtures.now.addingTimeInterval(1)))
    }

    /// Lays `view` out once, offscreen, so its body runs.
    func render(_ view: some View, size: CGSize = CGSize(width: 560, height: 700)) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
    }

    @Test func aRowWaitingOnTheStudioSaysSoAndTheListSaysWhatIsLeftOut() throws {
        let (model, _) = memoryPage()
        model.apply(.memoryNotes(notes: P.notes, more: 3))
        let note = try #require(model.memoryNotes.first)
        model.beginEditNote(note)
        model.updateNoteEditor("Prefer small commits")
        model.commitNoteEditor()
        #expect(MemoryRow.state(note, in: model.supervisorPage.memory) == "Saving…")
        render(MemoryView(model: model))
        #expect(model.supervisorPage.memory.more == 3)
        // The field's text is the editor's; with no editor it reads empty and typing does nothing.
        let field = NoteEditorField(model: model)
        #expect(field.text.wrappedValue.isEmpty)
        field.text.wrappedValue = "ignored"
        #expect(model.supervisorPage.memory.editor == nil)
        model.apply(.failure(HostError(.refused, message: "x", subject: ClientMessage.editNote(id: note.id, text: "").errorSubject)))
        model.beginEditNote(note)
        field.text.wrappedValue = "Prefer one concern per commit"
        #expect(model.supervisorPage.memory.editor?.text == "Prefer one concern per commit")
    }

    @Test func theListFollowsTheKeyboardAndAClickTakesIt() {
        let (model, _) = memoryPage()
        let view = MemoryView(model: model)
        view.take(P.notes[1].id)
        #expect(model.supervisorPage.memory.hasKeyboard && model.supervisorPage.memory.selection == P.notes[1].id)
        view.focusMoved(true, false)
        #expect(!model.supervisorPage.memory.hasKeyboard)
        view.focusMoved(false, true)
        #expect(model.supervisorPage.memory.hasKeyboard)
        view.blurred()
        #expect(!model.supervisorPage.memory.hasKeyboard)
    }

    @Test func eachMenuRowSetsItsFilter() {
        let (model, sent) = memoryPage()
        sent.clear()
        let memory = model.supervisorPage.memory
        let filters = MemoryFilters(model: model, projects: MemoryStore.projects(in: model.memoryNotes))
        render(filters.kindChoice(.decision), size: CGSize(width: 200, height: 30))
        filters.kindChoice(.decision).pick()
        #expect(memory.kindFilter == .decision)
        filters.kindChoice(nil).pick()
        #expect(memory.kindFilter == nil)
        render(filters.scopeChoice(.global), size: CGSize(width: 200, height: 30))
        filters.scopeChoice(.global).pick()
        #expect(memory.scopeFilter == .global)
        filters.projectChoice(P.otherProject).pick()
        #expect(memory.scopeFilter == .project(P.otherProject))
        #expect(model.shownMemoryNotes.map(\.text) == ["The site deploys from main"])
        // A filtered scope is drawn as chosen; a project no note names is still named by its path.
        render(filters, size: CGSize(width: 400, height: 30))
        #expect(MemoryFilters.scopeTitle(.project("/Users/me/code/gone"), projects: filters.projects) == "gone")
        filters.scopeChoice(.all).pick()
        #expect(memory.scopeFilter == .all && sent.all.isEmpty)
    }

    @Test func aNoteWithoutAKindIsAFactAndAnEmptyReasonIsNone() {
        let bare = SupervisorNote(id: Fixtures.id(990), projectPath: "", text: "Plain", createdAt: Fixtures.now, reason: "  ", scope: .global)
        let note = MemoryNoteModel(bare, now: Fixtures.now)
        #expect(note.kind == .fact && note.reason == nil && note.projectPath == nil)
    }

    /// What waits on a note the host's new list no longer holds, or holds unchanged, is
    /// settled by the list; a selection on a note that went goes with it.
    @Test func aListThatDropsANoteSettlesWhatWaitedOnIt() throws {
        let (model, _) = memoryPage()
        let memory = model.supervisorPage.memory
        let kept = P.notes[0], gone = P.notes[2]
        memory.confirming = [gone.id]
        memory.saving = [kept.id, gone.id]
        memory.selection = gone.id
        model.apply(.memoryNotes(notes: P.notes.filter { $0.id != gone.id }, more: 0))
        #expect(memory.confirming.isEmpty && memory.selection == nil)
        // An unchanged note keeps waiting for the edit.
        #expect(memory.saving == [kept.id])
    }
}
