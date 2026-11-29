import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// S8: the project's notes. A "Proposed note" card and the page's notes list send the same
/// request; deleting asks the host; the list shows only what the host's state holds.
@MainActor
struct ProjectNotesTests {
    typealias F = ProjectFixtures

    static func note(_ n: Int, _ text: String, project: String = F.path) -> SupervisorNote {
        SupervisorNote(id: Fixtures.id(800 + n), projectPath: project, text: text, createdAt: Fixtures.ago(3_600))
    }

    static func notes(_ count: Int) -> [SupervisorNote] {
        (0..<count).map { note($0, "Note \($0)") }
    }

    let model = Models.projectPage(state: F.state(ideas: [], thread: []))
    let sent = SentMessages()

    init() {
        let sent = sent
        model.onSend = { sent.record($0) }
    }

    func show(notes: [SupervisorNote], thread: [ThreadMessage] = []) {
        model.apply(.projectState(F.state(ideas: [], thread: thread, notes: notes)))
    }

    /// The message proposing `action`, applied to the page.
    func propose(_ n: Int, _ action: ThreadAction) -> UUID {
        let message = LogoFixtures.proposal(n, action)
        model.apply(.threadMessage(message))
        return message.id
    }

    func card(_ id: UUID) throws -> NoteProposalModel {
        try #require(model.projectPage?.noteProposal(id))
    }

    @Test func theCardAndTheListSendTheSameRequest() {
        let id = propose(1, .saveNote(projectPath: F.path, text: "We release on Fridays", kind: .fact, scope: .project))
        model.saveProposedNote(messageId: id)
        model.addNote("We release on Fridays")
        #expect(sent.all == [
            .addSupervisorNote(projectPath: F.path, text: "We release on Fridays"),
            .addSupervisorNote(projectPath: F.path, text: "We release on Fridays"),
        ])
    }

    @Test func theCardIsInertWhenFullOrAlreadySaved() throws {
        let message = LogoFixtures.proposal(2, .saveNote(projectPath: F.path, text: "We release on Fridays"))
        let id = message.id
        show(notes: [], thread: [message])
        let page = try #require(model.projectPage)
        #expect(page.noteBlock("We release on Fridays") == nil)
        show(notes: [Self.note(1, "we  release on FRIDAYS")], thread: [message])
        #expect(page.noteBlock("We release on Fridays") == .saved)
        #expect(NoteSaveBlock.saved.label == "Saved")
        model.saveProposedNote(messageId: id)
        model.addNote(" We release on fridays ")
        show(notes: Self.notes(SupervisorNoteLimits.maxNotes), thread: [message])
        #expect(page.noteBlock("We release on Fridays") == .full)
        #expect(NoteSaveBlock.full.label == "20 notes is the limit")
        model.saveProposedNote(messageId: id)
        model.addNote("Something new")
        #expect(sent.all.isEmpty)
    }

    @Test func deletingAsksTheHostAndTheListFollowsTheState() throws {
        show(notes: [Self.note(1, "Keep it"), Self.note(2, "Drop it")])
        let page = try #require(model.projectPage)
        #expect(page.notes.map(\.text) == ["Keep it", "Drop it"])
        model.deleteNote(Fixtures.id(802))
        #expect(sent.all == [.deleteSupervisorNote(projectPath: F.path, id: Fixtures.id(802))])
        // Nothing is removed until the host says so.
        #expect(page.notes.count == 2)
        show(notes: [Self.note(1, "Keep it")])
        #expect(page.notes.map(\.text) == ["Keep it"])
        // A note the page does not list is not asked about.
        model.deleteNote(Fixtures.id(802))
        #expect(sent.all.count == 1)
    }

    @Test func nothingIsSentWhileDisconnected() {
        show(notes: [Self.note(1, "Keep it")])
        let id = propose(3, .saveNote(projectPath: F.path, text: "Fridays"))
        model.apply(.reconnecting(attempt: 1))
        model.saveProposedNote(messageId: id)
        model.addNote("Fridays")
        model.deleteNote(Fixtures.id(801))
        #expect(sent.all.isEmpty)
    }

    @Test func theListFieldTrimsAndRefusesWhatTheHostWouldRefuse() {
        model.addNote("  \n ")
        model.addNote(String(repeating: "x", count: SupervisorNoteLimits.maxBytes + 1))
        model.addNote("\n Fridays only \n")
        #expect(sent.all == [.addSupervisorNote(projectPath: F.path, text: "Fridays only")])
    }

    @Test func aGlobalOrCutNoteIsNeverSavedFromTheCard() throws {
        let global = propose(4, .saveNote(projectPath: F.path, text: "Short commits", kind: .preference, scope: .global))
        #expect(try card(global).isGlobal)
        model.saveProposedNote(messageId: global)
        let cut = propose(5, .saveNote(projectPath: F.path, text: String(repeating: "\u{0301}", count: 600)))
        model.saveProposedNote(messageId: cut)
        model.saveProposedNote(messageId: UUID())
        #expect(sent.all.isEmpty)
    }

    @Test func thePageKeepsOnlyItsOwnUsableNotes() throws {
        show(notes: [Self.note(1, "Mine"), Self.note(2, "Theirs", project: F.other), Self.note(3, "\u{1B}\u{200B}")]
            + Self.notes(30))
        let page = try #require(model.projectPage)
        #expect(page.notes.first?.text == "Mine")
        #expect(page.notes.count == SupervisorNoteLimits.maxNotes - 1)
        #expect(!page.notes.contains { $0.text == "Theirs" })
        #expect(ProjectNotes.count(page) == "19 of 20")
    }

    @Test func theCardsAndFieldsButtonsSendOnlyWhatTheyShow() throws {
        let id = propose(6, .saveNote(projectPath: F.path, text: "Fridays only"))
        let proposal = try card(id)
        let page = try #require(model.projectPage)
        let card = NoteCard(model: model, messageId: id, proposal: proposal)
        let gate = FullTextGate(proposal.text, intact: true, layout: .fits)
        #expect(NoteCard.canSave(proposal, in: model, gate: gate))
        #expect(!NoteCard.canSave(proposal, in: model, gate: FullTextGate(proposal.text, intact: true, layout: .overflows)))
        #expect(!NoteCard.canSave(proposal, in: model, gate: FullTextGate("Other", intact: true, layout: .fits)))
        card.expand()
        card.save()
        #expect(NoteField.canAdd(" Fridays ", in: model, page: page))
        #expect(!NoteField.canAdd(" ", in: model, page: page))
        let field = NoteField(model: model, page: page)
        field.submit()
        field.reportFocus()
        field.endEditing()
        #expect(!model.isEditingText)
        ProjectNoteRow(model: model, note: try #require(ProjectNoteModel(Self.note(1, "Keep it")))).delete()
        // The live card is gone: Save sends nothing.
        model.apply(.projectState(F.state(ideas: [], thread: [])))
        card.save()
        #expect(sent.all.allSatisfy { if case .addSupervisorNote = $0 { true } else { false } })
    }

    @Test func aCardWithoutAPageSavesNothing() throws {
        let id = propose(7, .saveNote(projectPath: F.path, text: "Fridays"))
        let proposal = try card(id)
        model.closeProjectPage()
        #expect(!NoteCard.canSave(proposal, in: model, gate: FullTextGate(proposal.text, intact: true, layout: .fits)))
        model.addNote("Fridays")
        #expect(sent.all.allSatisfy { if case .closeProject = $0 { true } else { false } })
    }
}

/// The notes list above the ideas, and the card's three endings.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct ProjectNotesSnapshotTests {
    typealias F = ProjectFixtures

    @Test func theNotesListAndTheCards() throws {
        let saved = ProjectNotesTests.note(1, "We release on Fridays")
        let messages = [
            LogoFixtures.proposal(41, .saveNote(projectPath: F.path, text: "Never touch Legacy/ without asking.")),
            LogoFixtures.proposal(42, .saveNote(projectPath: F.path, text: "We release on Fridays")),
            LogoFixtures.proposal(43, .saveNote(projectPath: F.path, text: "Prefer short commits", kind: .preference, scope: .global)),
        ]
        let model = Models.projectPage(state: F.state(ideas: [], thread: messages, notes: [saved, ProjectNotesTests.note(2, "CI runs on the Studio")]))
        let page = try #require(model.projectPage)
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ProjectNotes(model: model, page: page)
                ForEach(page.thread) { message in
                    ThreadActionCards(model: model, messageId: message.id, proposals: message.actions, surface: .project)
                }
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 580, height: 720), named: "project-notes")
    }

    @Test func aFullListSaysSoAndAnEmptyOneInvites() throws {
        let full = Models.projectPage(state: F.state(ideas: [], thread: [], notes: ProjectNotesTests.notes(SupervisorNoteLimits.maxNotes)))
        let empty = Models.projectPage(state: F.state(ideas: [], thread: []))
        let view = Canvas(alignment: .top) {
            HStack(alignment: .top, spacing: 12) {
                ProjectNotes(model: empty, page: empty.projectPage!).frame(width: 360)
                ProjectNotes(model: full, page: full.projectPage!).frame(width: 360)
            }
        }
        assertAppearances(of: view, size: CGSize(width: 800, height: 900), named: "project-notes-limits")
    }
}
