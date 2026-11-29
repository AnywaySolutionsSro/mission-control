import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// A draft's mentions go with it: only those still in its text, through the offline queue
/// and "Send again", and an uploaded image becomes an image mention.
@MainActor
struct MentionSendTests {
    static let id = CommandPaletteTests.id
    static let planner = Mention(kind: .agent, name: "planner", path: nil)
    static let file = Mention(kind: .file, name: "a.swift", path: "src/a.swift")
    let base = MentionModelTests()

    var sent: SentMessages { base.sent }

    var sentMentions: [[Mention]?] {
        sent.all.compactMap { if case .sendText(_, _, _, let mentions, _) = $0 { mentions } else { nil } }
    }

    /// A model whose draft holds `@planner` (accepted) and then `rest`.
    func modelWithMention(_ rest: String = "check this") -> AppModel {
        let model = base.makeModel()
        base.type("@pla", in: model)
        model.acceptMention()
        model.setComposerDraft(model.composerDraft(for: Self.id) + rest, for: Self.id)
        return model
    }

    @Test func sendingCarriesTheDraftsMentions() {
        let model = modelWithMention()
        model.sendComposer()
        #expect(sentMentions == [[Self.planner]])
        #expect(model.composerMentions[Self.id] == nil)
        #expect(model.composerDraft(for: Self.id).isEmpty)
        #expect(model.pendingInputs(for: Self.id).first?.mentions == [Self.planner])
    }

    /// Deleting a mention's text drops the mention; a message without any sends none (nil).
    @Test func aMentionWhoseTextWentIsNotSent() {
        let model = modelWithMention()
        model.setComposerDraft("@plannerX check this", for: Self.id)
        #expect(model.draftMentions(for: Self.id).isEmpty)
        model.sendComposer()
        #expect(sentMentions == [nil])
    }

    @Test func queuedWhileReconnectingTheMentionsWaitToo() {
        let model = modelWithMention()
        model.apply(.reconnecting(attempt: 1))
        model.sendComposer()
        #expect(sentMentions.isEmpty)
        model.apply(.event(seq: 10, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.connected)
        #expect(sentMentions == [[Self.planner]])
    }

    @Test func sendAgainSendsTheMentionsAgain() throws {
        let model = modelWithMention()
        model.sendComposer()
        let id = try #require(sent.all.last?.sentClientId)
        model.apply(.inputState(sessionId: Self.id, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.id)
        model.apply(.inputState(sessionId: Self.id, clientId: id, state: .dropped))
        // Taken back: the text returns to the composer (the chip went with it).
        #expect(model.pendingInputs(for: Self.id).isEmpty)
        model.sendComposer()
        let second = try #require(sent.all.last?.sentClientId)
        model.apply(.inputState(sessionId: Self.id, clientId: second, state: .dropped))
        model.sendAgain(second, sessionId: Self.id)
        #expect(sentMentions.last == [Self.planner])
        #expect(sentMentions.count == 3)
    }

    @Test func aTakeBackKeepsTheMentionsOnTheChip() throws {
        let model = modelWithMention()
        model.sendComposer()
        let id = try #require(sent.all.last?.sentClientId)
        model.apply(.inputState(sessionId: Self.id, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.id)
        #expect(model.pendingInputs(for: Self.id).first?.isTakingBack == true)
        #expect(model.pendingInputs(for: Self.id).first?.mentions == [Self.planner])
        model.apply(.reconnecting(attempt: 1))
        #expect(model.pendingInputs(for: Self.id).first?.isTakingBack == false)
        #expect(model.pendingInputs(for: Self.id).first?.mentions == [Self.planner])
        model.apply(.inputState(sessionId: Self.id, clientId: id, state: .delivered))
    }

    /// With attachments: the draft's mentions, then an image mention for each stored image.
    @Test func anUploadedImageBecomesAnImageMention() {
        let model = modelWithMention()
        model.attachments.drafts[Self.id] = [AttachmentFixtures.uploaded, AttachmentFixtures.uploadedText, AttachmentFixtures.image]
        let draft = model.composerDraft(for: Self.id)
        model.finishAttachmentSend(Self.id, draft: draft, paths: ["/studio/a.png", "/studio/log.txt"], mentions: [Self.planner])
        let image = Mention(kind: .image, name: "Screenshot 2026-11-28 at 10.41.png", path: "/studio/a.png")
        #expect(sentMentions == [[Self.planner, image]])
        #expect(model.composerMentions[Self.id] == nil)
    }

    @Test func mentionsOfAGoneSessionGo() {
        let model = modelWithMention()
        let rest = Fixtures.sessions.filter { $0.id != Self.id }
        model.apply(.event(seq: 10, .snapshot(sessions: rest, pending: [])))
        #expect(model.composerMentions[Self.id] == nil)
    }

    // MARK: DraftMentions

    @Test func aDraftKeepsEachMentionOnceUpToTheLimit() {
        let once = DraftMentions.adding(Self.planner, to: DraftMentions.adding(Self.planner, to: []))
        #expect(once == [Self.planner])
        let full = (0..<DraftMentions.limit).map { Mention(kind: .agent, name: "a\($0)", path: nil) }
        #expect(DraftMentions.adding(Self.file, to: full) == full)
    }

    /// Chips stand only on whole words, every time the text appears.
    @Test func chipRangesAreWholeWords() {
        let text = "@src/a.swift and @src/a.swiftly, then @planner\n@src/a.swift"
        let ranges = DraftMentions.ranges(of: [Self.file, Self.planner, Self.file], in: text)
        let shown = ranges.map { (text as NSString).substring(with: $0) }
        #expect(shown == ["@src/a.swift", "@src/a.swift", "@planner"])
        #expect(ranges.map(\.location) == [0, 47, 38])
        #expect(DraftMentions.present([Self.file, Self.planner], in: "x@planner @src/a.swift") == [Self.file])
        #expect(DraftMentions.ranges(of: [Self.planner], in: "").isEmpty)
        // An emoji right after the text joins the word: no chip.
        #expect(DraftMentions.ranges(of: [Self.planner], in: "@planner👍").isEmpty)
    }

    @Test func onlyStoredImagesBecomeMentions() {
        let mentions = DraftMentions.images(from: [
            AttachmentFixtures.image, AttachmentFixtures.uploadedText, AttachmentFixtures.uploaded,
        ])
        #expect(mentions.map(\.kind) == [.image])
    }
}

/// A ready image, a stored image and a stored text file.
@MainActor
enum AttachmentFixtures {
    static let image = AttachmentSamples.image
    static let uploaded = AttachmentSamples.uploaded
    static let uploadedText = AttachmentSamples.make("log.txt", kind: .file, state: .uploaded(path: "/studio/log.txt"))
}
