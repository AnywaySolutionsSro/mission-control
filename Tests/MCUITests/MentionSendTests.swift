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
        sent.all.compactMap { if case .sendText(_, _, _, let mentions, _, _) = $0 { mentions } else { nil } }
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

    /// With attachments: the draft's mentions, then an image mention for each image stored
    /// in the session's folder, by its path there. One stored elsewhere stays text only.
    @Test func anUploadedImageBecomesAnImageMention() {
        let model = modelWithMention()
        let inside = AttachmentSamples.make("shot.png", state: .uploaded(path: "/Users/me/code/mission-control/.octopod/shot.png"))
        model.attachments.drafts[Self.id] = [inside, AttachmentFixtures.uploaded, AttachmentFixtures.uploadedText]
        let draft = model.composerDraft(for: Self.id)
        model.finishAttachmentSend(Self.id, draft: draft, paths: ["/studio/a.png"], mentions: [Self.planner])
        let image = Mention(kind: .image, name: "shot.png", path: ".octopod/shot.png")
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

    /// Only stored images inside the folder, at a contained path, become mentions.
    /// Punctuation that ends a sentence or a bracket may follow a mention; anything that would
    /// make it another name may not.
    @Test func punctuationAfterAMentionKeepsIt() {
        let kept = ["@src/a.swift, and", "see @src/a.swift)", "see @src/a.swift.", "@src/a.swift.\nnext", "@src/a.swift?", "@src/a.swift\""]
        for text in kept {
            #expect(DraftMentions.present([Self.file], in: text) == [Self.file], "\(text)")
        }
        // Before it, only the start or whitespace: the picker never puts one after anything else.
        let dropped = ["@src/a.swift.bak", "@src/a.swift/x", "@src/a.swift-old", "@src/a.swiftx", "x@src/a.swift", "(@src/a.swift)"]
        for text in dropped {
            #expect(DraftMentions.present([Self.file], in: text).isEmpty, "\(text)")
        }
    }

    @Test func onlyStoredImagesInTheFolderBecomeMentions() {
        func stored(_ path: String, kind: AttachmentKind = .image) -> ComposerAttachment {
            AttachmentSamples.make("x.png", kind: kind, state: .uploaded(path: path))
        }
        let attachments = [
            AttachmentFixtures.image, stored("/p/a.png", kind: .file), stored("/p/a.png"), stored("/p/../etc/a.png"),
            stored("/pa/b.png"), stored("/p/sub/c.png"), stored("/p/"), stored("/p/dir/"), stored("/p/e\u{202E}gnp.png"), stored("/elsewhere/d.png"),
        ]
        #expect(DraftMentions.images(from: attachments, in: "/p").compactMap(\.path) == ["a.png", "sub/c.png"])
        #expect(DraftMentions.images(from: attachments, in: "/p/").compactMap(\.path) == ["a.png", "sub/c.png"])
        #expect(DraftMentions.images(from: attachments, in: "/").isEmpty)
        #expect(DraftMentions.images(from: attachments, in: "").isEmpty)
    }

    /// An image in the host's upload folder of this session is named by its host path.
    @Test func anUploadOfThisSessionIsMentionedByItsHostPath() {
        func stored(_ path: String) -> ComposerAttachment {
            AttachmentSamples.make("x.png", kind: .image, state: .uploaded(path: path))
        }
        let upload = "/studio/root/attachments/s-1/shot-0a1b.png"
        let attachments = [
            stored(upload), stored("/studio/root/attachments/s-2/b.png"), stored("/studio/root/attachments/s-1/../x.png"),
            stored("/studio/root/other/s-1/c.png"), stored("/studio/root/attachments/s-1/"), stored("/p/a.png"),
        ]
        #expect(DraftMentions.images(from: attachments, in: "/p", sessionId: "s-1").compactMap(\.path) == [upload, "a.png"])
        #expect(DraftMentions.images(from: attachments, in: "/p").compactMap(\.path) == ["a.png"])
        #expect(!DraftMentions.isUpload("relative/attachments/s-1/a.png", of: "s-1"))
        #expect(!DraftMentions.isUpload("/attachments/s-1/a.png", of: ""))
    }
}

/// A ready image, a stored image and a stored text file.
@MainActor
enum AttachmentFixtures {
    static let image = AttachmentSamples.image
    static let uploaded = AttachmentSamples.uploaded
    static let uploadedText = AttachmentSamples.make("log.txt", kind: .file, state: .uploaded(path: "/studio/log.txt"))
}
