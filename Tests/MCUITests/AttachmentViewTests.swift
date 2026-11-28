import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import MCUI

/// A drag in progress over a view, for the text view's drop methods.
final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    @MainActor init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

/// A private pasteboard (never the user's clipboard), released after the test.
@MainActor
final class TestPasteboard {
    let board = NSPasteboard(name: NSPasteboard.Name("mc-test-\(UUID().uuidString)"))
    isolated deinit { board.releaseGlobally() }

    func files(_ urls: [URL]) -> NSPasteboard {
        board.clearContents()
        board.writeObjects(urls as [NSURL])
        return board
    }

    func image(_ data: Data, type: NSPasteboard.PasteboardType = .png, text: String? = nil) -> NSPasteboard {
        board.clearContents()
        board.setData(data, forType: type)
        if let text { board.setString(text, forType: .string) }
        return board
    }

    func text(_ text: String) -> NSPasteboard {
        board.clearContents()
        board.setString(text, forType: .string)
        return board
    }
}

/// Records what a composer's attachment actions were asked.
@MainActor
final class ActionLog {
    var added: [[AttachmentCandidate]] = []
    var removed: [UUID] = []
    var actions: AttachmentActions {
        AttachmentActions(add: { self.added.append($0) }, remove: { self.removed.append($0) })
    }
}

@MainActor
struct AttachmentInputTests {
    @Test func pasteboardsOfferFilesThenImagesWithoutText() {
        let bench = AttachmentBench()
        let pasteboard = TestPasteboard()
        let url = bench.file("a.txt", Data("x".utf8))
        #expect(AttachmentPasteboard.candidates(in: pasteboard.files([url])) == [.file(url)])
        #expect(AttachmentPasteboard.offersAttachments(pasteboard.board))
        let png = AttachmentBench.image()
        #expect(AttachmentPasteboard.candidates(in: pasteboard.image(png)) == [.imageData(png)])
        #expect(AttachmentPasteboard.offersAttachments(pasteboard.board))
        // Rich text that carries a picture of itself stays text.
        #expect(AttachmentPasteboard.candidates(in: pasteboard.image(png, text: "hello")).isEmpty)
        #expect(!AttachmentPasteboard.offersAttachments(pasteboard.board))
        #expect(AttachmentPasteboard.candidates(in: pasteboard.text("plain")).isEmpty)
        // An image type announced without data.
        pasteboard.board.clearContents()
        pasteboard.board.declareTypes([.tiff], owner: nil)
        #expect(AttachmentPasteboard.candidates(in: pasteboard.board).isEmpty)
    }

    @Test func dropsLoadFilesAndImages() async {
        let bench = AttachmentBench()
        let url = bench.file("a.txt", Data("x".utf8))
        let png = AttachmentBench.image()
        let file = NSItemProvider(contentsOf: url)!
        let image = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        let text = NSItemProvider(object: "words" as NSString)
        let found = await AttachmentDrop.candidates(from: [file, image, text])
        #expect(found.count == 2)
        #expect(found.first == .file(url))
        guard case .imageData(let data)? = found.last else {
            Issue.record("expected the image")
            return
        }
        #expect(!data.isEmpty)
    }

    @Test func theComposerRoutesPicksAndPastes() async {
        let bench = AttachmentBench()
        let log = ActionLog()
        let pasteboard = TestPasteboard()
        let url = bench.file("a.txt", Data("x".utf8))
        let composer = Composer(
            text: .constant(""), isFocused: .constant(false), agent: .claude, permissionMode: .rules,
            attachmentActions: log.actions, onSend: {})
        composer.pickFiles()
        composer.picked(.success([url]))
        composer.picked(.success([]))
        composer.picked(.failure(CocoaError(.userCancelled)))
        #expect(log.added == [[.file(url)]])
        composer.removeAttachment(Fixtures.id(1))
        #expect(log.removed == [Fixtures.id(1)])
        #expect(composer.pasteboardHandler != nil)
        #expect(composer.takePasteboard(pasteboard.files([url])))
        #expect(!composer.takePasteboard(pasteboard.text("words")))
        #expect(log.added.count == 2)
        // Without actions (or while off) nothing is taken.
        let plain = Composer(text: .constant(""), isFocused: .constant(false), agent: .claude, permissionMode: .rules, onSend: {})
        #expect(plain.pasteboardHandler == nil)
        #expect(!plain.takePasteboard(pasteboard.files([url])))
        plain.removeAttachment(UUID())
        plain.picked(.success([url]))
        let off = Composer(
            text: .constant(""), isFocused: .constant(false), agent: .claude, permissionMode: .rules,
            disabledReason: Composer.ended, attachmentActions: log.actions, onSend: {})
        #expect(!off.takePasteboard(pasteboard.files([url])))
        #expect(log.added.count == 2)
    }

    @Test func attachmentsLetTheComposerSendWithoutTextUnlessOneIsRefused() {
        func composer(_ attachments: [ComposerAttachment], text: String = "") -> Composer {
            Composer(
                text: .constant(text), isFocused: .constant(false), agent: .claude, permissionMode: .rules,
                attachments: attachments, onSend: {})
        }
        #expect(!composer([]).canSubmit)
        #expect(composer([AttachmentSamples.image]).canSubmit)
        #expect(!composer([AttachmentSamples.image, AttachmentSamples.refused], text: "hi").canSubmit)
    }

    @Test func theTextViewTurnsPastesAndDropsIntoAttachments() {
        let bench = AttachmentBench()
        let pasteboard = TestPasteboard()
        let url = bench.file("a.txt", Data("x".utf8))
        let view = ComposerTextView.make(font: .systemFont(ofSize: 14), width: 300, height: 20)
        view.pasteboard = pasteboard.board
        var taken: [NSPasteboard] = []
        view.onPasteboard = { taken.append($0); return true }
        #expect(view.acceptableDragTypes.contains(.fileURL))

        // ⌘V of copied files: attachments, nothing typed.
        _ = pasteboard.files([url])
        let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        #expect(view.validateUserInterfaceItem(paste))
        view.paste(nil)
        #expect(taken.count == 1)
        #expect(view.string.isEmpty)
        let drag = FakeDrag(pasteboard.board)
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.draggingUpdated(drag) == .copy)
        #expect(view.performDragOperation(drag))
        #expect(taken.count == 2)

        // Text pastes as text.
        _ = pasteboard.text("words")
        view.paste(nil)
        #expect(view.string == "words")
        #expect(taken.count == 2)
        #expect(view.validateUserInterfaceItem(paste))
        view.isEditable = false
        #expect(!view.validateUserInterfaceItem(paste))
        view.isEditable = true
        let other = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        _ = view.validateUserInterfaceItem(other)
        let textDrag = FakeDrag(pasteboard.board)
        _ = view.draggingEntered(textDrag)
        _ = view.draggingUpdated(textDrag)
        _ = view.performDragOperation(textDrag)

        // A handler that declines leaves the default.
        _ = pasteboard.files([url])
        view.onPasteboard = { _ in false }
        _ = view.performDragOperation(FakeDrag(pasteboard.board))
        view.onPasteboard = nil
        #expect(!view.takesAttachments(from: pasteboard.board))
    }

    @Test func bubbleLinesNamingSentAttachmentsBecomeThumbnails() {
        let known = ["/studio/a.png": AttachmentSamples.uploaded]
        let split = BubbleAttachmentMatch.split("Look\n\n/studio/a.png\n/other/b.png", known: known)
        #expect(split.text == "Look\n\n/other/b.png")
        #expect(split.attachments == [AttachmentSamples.uploaded])
        #expect(BubbleAttachmentMatch.split("Look", known: [:]).text == "Look")
        #expect(BubbleAttachmentMatch.split("Look", known: known).attachments.isEmpty)
        #expect(BubbleAttachmentMatch.split("  /studio/a.png ", known: known).text.isEmpty)
    }

    @Test func theDropAreaRoutesDropsThroughTheAddPath() async {
        let bench = AttachmentBench()
        let log = ActionLog()
        let url = bench.file("a.txt", Data("x".utf8))
        let png = AttachmentBench.image()
        let file = NSItemProvider(contentsOf: url)!
        let image = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        #expect(!AttachmentDropRouter.accept([], actions: log.actions, isEnabled: true))
        #expect(AttachmentDropRouter.accept([file], actions: log.actions, isEnabled: true))
        #expect(AttachmentDropRouter.accept([image], actions: log.actions, isEnabled: true))
        #expect(await until { log.added.count == 2 })
        #expect(AttachmentDropRouter.accept([NSItemProvider(object: "words" as NSString)], actions: log.actions, isEnabled: true))
        // Disabled (no session, ended, disconnected) or without actions: refused, nothing added.
        #expect(!AttachmentDropRouter.accept([file], actions: log.actions, isEnabled: false))
        #expect(!AttachmentDropRouter.accept([file], actions: nil, isEnabled: true))
        #expect(log.added.count == 2)
        let area = AttachmentDropArea(actions: log.actions, isEnabled: true)
        #expect(area.accept([file]))
        #expect(await until { log.added.count == 3 })
        #expect(!AttachmentDropArea(actions: log.actions, isEnabled: false).accept([file]))
    }

    @Test func theOverlayShowsOnlyOverAnAreaThatTakesTheDrop() {
        #expect(AttachmentDropArea.overlayOpacity(isTargeted: true, isEnabled: true, hasActions: true) == 1)
        #expect(AttachmentDropArea.overlayOpacity(isTargeted: false, isEnabled: true, hasActions: true) == 0)
        #expect(AttachmentDropArea.overlayOpacity(isTargeted: true, isEnabled: false, hasActions: true) == 0)
        #expect(AttachmentDropArea.overlayOpacity(isTargeted: true, isEnabled: true, hasActions: false) == 0)
    }

    @Test func imageChipsShowNoNameAndFilesKeepTheirs() {
        let image = AttachmentChip(attachment: AttachmentSamples.image, onRemove: { _ in })
        let file = AttachmentChip(attachment: AttachmentSamples.uploading, onRemove: { _ in })
        #expect(!image.showsName)
        #expect(file.showsName)
        let failedImage = AttachmentChip(attachment: AttachmentSamples.failed, onRemove: { _ in })
        #expect(!failedImage.showsName)
        #expect(failedImage.hasProblem)
    }

    @Test func chipsAndButtonsAct() {
        var removed: [UUID] = []
        AttachmentChip(attachment: AttachmentSamples.image) { removed.append($0) }.remove()
        #expect(removed == [AttachmentSamples.image.id])
        #expect(AttachmentChip(attachment: AttachmentSamples.failed, onRemove: { _ in }).hasProblem)
        #expect(!AttachmentChip(attachment: AttachmentSamples.uploading, onRemove: { _ in }).hasProblem)
        #expect(AttachmentThumbnail(attachment: AttachmentSamples.image, size: 10).image != nil)
    }
}

/// Attachments in each state, with real thumbnails.
@MainActor
enum AttachmentSamples {
    static func make(_ name: String, kind: AttachmentKind = .image, gray: CGFloat = 0.5, state: ComposerAttachment.State) -> ComposerAttachment {
        ComposerAttachment(
            id: UUID(), name: name, kind: kind, localURL: URL(fileURLWithPath: "/tmp/" + name), sizeBytes: 482_133,
            thumbnail: kind == .image ? AttachmentIntake.thumbnail(of: AttachmentBench.image(width: 320, height: 200, gray: gray)) : nil,
            state: state)
    }

    static let image = make("Screenshot 2026-11-28 at 10.41.png", state: .ready)
    static let uploading = make("build-log.txt", kind: .file, state: .uploading(0.42))
    static let refused = make("recording.mov", kind: .file, state: .refused("Too big (files up to 10 MB)"))
    static let failed = make("diagram.png", gray: 0.2, state: .failed("Upload failed. Send to try again"))
    static let uploaded = make("Screenshot 2026-11-28 at 10.41.png", state: .uploaded(path: "/studio/a.png"))
    static let secondUploaded = make("error-dialog.png", gray: 0.25, state: .uploaded(path: "/studio/b.png"))
}

@MainActor
struct AttachmentSnapshotTests {
    @Test func composerWithChips() {
        let log = ActionLog()
        let view = Canvas(alignment: .bottom) {
            Composer(
                text: .constant("Why does the layout break here?"), isFocused: .constant(true), agent: .claude,
                permissionMode: .rules, modelName: "Opus", contextUsed: 0.21,
                attachments: [AttachmentSamples.image, AttachmentSamples.uploading, AttachmentSamples.refused, AttachmentSamples.failed],
                attachmentActions: log.actions, onSend: {})
        }
        assertAppearances(of: view, size: CGSize(width: 860, height: 300), named: "composer-attachments")
    }

    @Test func imageOnlyChips() {
        let view = Canvas(alignment: .topLeading) {
            AttachmentChipRow(
                attachments: [AttachmentSamples.image, AttachmentSamples.secondUploaded, AttachmentSamples.failed, AttachmentSamples.uploading],
                onRemove: { _ in })
                .padding(Metrics.lg)
        }
        assertAppearances(of: view, size: CGSize(width: 520, height: 120), named: "image-only-chips")
    }

    @Test func theDropOverlay() {
        let view = Canvas {
            AttachmentDropOverlay()
        }
        assertAppearances(of: view, size: CGSize(width: 640, height: 360), named: "drop-overlay")
    }

    @Test func aSentMessageWithThumbnails() {
        let text = "The dialog is cut off on the right.\n\n/studio/a.png\n/studio/b.png"
        let known = ["/studio/a.png": AttachmentSamples.uploaded, "/studio/b.png": AttachmentSamples.secondUploaded]
        let row = TimelineRow.user(id: "u1", at: Fixtures.now, text: text)
        assertAppearances(
            of: Canvas { TimelineRowView(row: row, attachments: known) }, size: CGSize(width: 760, height: 260),
            named: "user-bubble-attachments")
    }

    @Test func aBubbleWithOnlyAnAttachmentAndOneNotUploaded() {
        // Rendered for its layout, not compared: the name stands in for a path it lacks.
        let bare = AttachmentSamples.make("no-thumbnail.png", state: .ready)
        let plain = ComposerAttachment(
            id: UUID(), name: bare.name, kind: .image, localURL: bare.localURL, sizeBytes: 1, thumbnail: nil, state: .ready)
        let view = Canvas {
            BubbleAttachments(attachments: [AttachmentSamples.image, AttachmentSamples.uploading, plain, AttachmentSamples.refused])
        }
        let controller = NSHostingController(rootView: view.frame(width: 400, height: 200))
        #expect(renderPNG(controller, size: CGSize(width: 400, height: 200)) != nil)
        let row = TimelineRow.user(id: "u2", at: Fixtures.now, text: "/studio/a.png")
        let bubble = NSHostingController(
            rootView: Canvas { TimelineRowView(row: row, attachments: ["/studio/a.png": AttachmentSamples.uploaded]) }
                .frame(width: 400, height: 200))
        #expect(renderPNG(bubble, size: CGSize(width: 400, height: 200)) != nil)
    }
}
