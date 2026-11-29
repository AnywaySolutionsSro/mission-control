import AppKit
import MCClient
import MCProtocol
import SwiftUI
import Testing
import WebKit
@testable import MCUI

/// Records what would be shown in Finder.
@MainActor
final class RevealRecorder: ArtifactRevealing {
    private(set) var revealed: [[URL]] = []
    func activateFileViewerSelecting(_ fileURLs: [URL]) { revealed.append(fileURLs) }
}

/// Plays the host for the model: records sends and answers them through `apply`.
@MainActor
final class ArtifactHostStub {
    var sent: [ClientMessage] = []
    var respond: (ClientMessage) -> [ServerMessage] = { _ in [] }
    weak var model: ArtifactsModel?

    func handle(_ message: ClientMessage) {
        sent.append(message)
        let replies = respond(message)
        Task { @MainActor in
            for reply in replies { self.model?.apply(reply) }
        }
    }
}

enum ArtifactFixtures {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func item(_ path: String, kind: ArtifactKind, size: Int64, age: TimeInterval, directory: Bool = false, origin: ArtifactOrigin, project: String = "/Users/me/code/docs-site") -> ArtifactInfo {
        ArtifactInfo(
            projectPath: project, relativePath: path, kind: kind, sizeBytes: size, modifiedAt: now.addingTimeInterval(-age),
            isDirectory: directory, origin: origin)
    }

    static let items: [ArtifactInfo] = [
        item("notes/plan.md", kind: .markdown, size: 2_048, age: 30, origin: .pinned),
        item("src/report.html", kind: .html, size: 18_000, age: 300, origin: .changedInGit),
        item("docs/diagram.png", kind: .image, size: 240_000, age: 7_200, origin: .changedInGit),
        item("Package.swift", kind: .text, size: 1_200, age: 90_000, origin: .changedInGit),
        item("build/Release/Docs Site.app", kind: .appBundle, size: 48_000_000, age: 600, directory: true, origin: .buildOutput),
        item("dist/docs-site-1.2.dmg", kind: .diskImage, size: 52_000_000, age: 900, origin: .buildOutput),
        item("dist/manual.pdf", kind: .pdf, size: 900_000, age: 1_000, origin: .buildOutput),
    ]
}

/// `eventually` under the name these suites use: bounded by main-actor turns, not seconds.
@MainActor
func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    await eventually(condition)
}

@MainActor
@Suite(.snapshots(record: .missing))
struct ArtifactsUITests {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-ui-art-\(UUID().uuidString.prefix(8))")
    let stub = ArtifactHostStub()
    let revealer = RevealRecorder()

    func makeModel(extractor: any ArchiveExtracting = DittoExtractor()) -> ArtifactsModel {
        let stub = stub
        let model = ArtifactsModel(
            downloadRoot: base.appendingPathComponent("Downloads"), previewRoot: base.appendingPathComponent("previews"),
            timing: .init(replyTimeout: .seconds(300), prepareTimeout: .seconds(300), retryDelay: .milliseconds(1), maxRetries: 0),
            extractor: extractor, revealer: revealer, send: { stub.handle($0) })
        stub.model = model
        return model
    }

    /// Serves `bytes` for every chunk request.
    func serve(_ bytes: Data) {
        stub.respond = { message in
            guard case .readArtifactChunk(_, let id, let offset, _) = message else { return [] }
            return [.artifactChunk(id: id, offset: offset, data: bytes, eof: true)]
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: base) }

    /// Waits for the model's task `key` (an artifact's download, or "preview") to end. The
    /// download inside it runs on the shared pool, not the main actor, so a count of
    /// main-actor polls does not bound it; its end does, and the downloader's own reply
    /// timeout bounds that.
    func finished(_ model: ArtifactsModel, _ key: String) async {
        let task = model.tasks[key]
        #expect(task != nil, "no task \(key)")
        await task?.value
    }

    // MARK: Model

    @Test func listingsAndNoticesComeFromTheHost() async {
        let model = makeModel()
        model.refresh(sessionId: "s")
        #expect(model.loading == ["s"])
        #expect(stub.sent == [.listArtifacts(sessionId: "s")])
        model.apply(.artifacts(sessionId: "s", items: ArtifactFixtures.items))
        #expect(model.listings["s"] == ArtifactFixtures.items && model.loading.isEmpty)
        model.apply(.artifactError(id: "x", code: .refused, message: "outside the project"))
        #expect(model.notice == "outside the project")
        model.apply(.artifactError(id: "y", code: .rateLimited, message: "ignored"))
        model.apply(.error("not for the panel"))
        #expect(model.notice == "outside the project")
        model.pin("  ", sessionId: "s")
        model.pinDraft = " notes.txt "
        model.pinDrafted(sessionId: "s")
        model.unpin("a.txt", sessionId: "s")
        #expect(model.pinDraft.isEmpty && model.notice == nil)
        #expect(stub.sent.dropFirst() == [
            .pinArtifact(sessionId: "s", relativePath: "notes.txt"), .unpinArtifact(sessionId: "s", relativePath: "a.txt"),
        ])
    }

    @Test func onTheStudioDownloadRevealsTheFileInPlace() {
        let model = makeModel()
        let artifact = ArtifactFixtures.items[1]
        model.download(artifact, sessionId: "s", isLocal: true)
        #expect(revealer.revealed == [[URL(fileURLWithPath: "/Users/me/code/docs-site/src/report.html")]])
        #expect(stub.sent.isEmpty && model.transfers.isEmpty)
        model.reveal(URL(fileURLWithPath: "/tmp/x"))
        #expect(revealer.revealed.count == 2)
    }

    @Test func remoteDownloadsReportProgressAndTheSavedFile() async throws {
        defer { cleanup() }
        let model = makeModel()
        serve(Data("hello".utf8))
        let artifact = ArtifactFixtures.items[3]
        model.download(artifact, sessionId: "s", isLocal: false)
        model.download(artifact, sessionId: "s", isLocal: false)
        #expect(model.transfers[artifact.id] == .running(0))
        await finished(model, artifact.id)
        guard case .done(let url)? = model.transfers[artifact.id] else {
            Issue.record("not finished: \(String(describing: model.transfers[artifact.id]))")
            return
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello")
        #expect(stub.sent.count == 1)
        // A late progress report never overrides the result.
        model.progress(artifact.id, 0.5)
        #expect(model.transfers[artifact.id] == .done(url))
    }

    @Test func failedAndCancelledDownloads() async throws {
        defer { cleanup() }
        let model = makeModel()
        stub.respond = { message in
            guard case .readArtifactChunk(_, let id, _, _) = message else { return [] }
            return [.artifactError(id: id, code: .notFound, message: "the file changed, list again")]
        }
        let artifact = ArtifactFixtures.items[3]
        model.download(artifact, sessionId: "s", isLocal: false)
        await finished(model, artifact.id)
        #expect(model.transfers[artifact.id] == .failed("the file changed, list again"))
        // An error for a running transfer is not a panel notice.
        #expect(model.notice == nil)
        stub.respond = { _ in [] }
        let other = ArtifactFixtures.items[0]
        model.download(other, sessionId: "s", isLocal: false)
        let cancelled = model.tasks[other.id]
        model.cancel(other.id)
        await cancelled?.value
        #expect(cancelled != nil && model.transfers[other.id] == nil)
    }

    @Test func errorsAreDescribedForPeople() {
        #expect(ArtifactsModel.describe(ArtifactTransferError.host(.refused, "nope")) == "nope")
        #expect(ArtifactsModel.describe(ArtifactTransferError.checksumMismatch).contains("Checksum"))
        #expect(ArtifactsModel.describe(ArtifactTransferError.unsafeArchive).contains("unsafe"))
        for error in [ArtifactTransferError.timedOut, .notConnected, .tooManyRetries] {
            #expect(ArtifactsModel.describe(error) == "The host stopped answering")
        }
        #expect(ArtifactsModel.describe(CocoaError(.fileNoSuchFile)) == "Download failed")
    }

    @Test func previewsByKindAndPlace() async throws {
        defer { cleanup() }
        let model = makeModel()
        let items = ArtifactFixtures.items
        model.openPreview(items[5], sessionId: "s", isLocal: false)
        #expect(model.preview == nil)
        let huge = ArtifactFixtures.item("big.txt", kind: .text, size: ArtifactsModel.maxPreviewBytes + 1, age: 0, origin: .pinned)
        model.openPreview(huge, sessionId: "s", isLocal: false)
        #expect(model.preview?.content == .failed("Too large to preview — download it instead"))
        model.openPreview(items[1], sessionId: "s", isLocal: true)
        #expect(model.preview?.content == .ready(URL(fileURLWithPath: "/Users/me/code/docs-site/src/report.html")))
        model.closePreview(isLocal: true)
        #expect(model.preview == nil)

        serve(Data("# Plan".utf8))
        model.openPreview(items[0], sessionId: "s", isLocal: false)
        #expect(model.preview?.content == .loading)
        await finished(model, "preview")
        guard case .ready(let url)? = model.preview?.content else {
            Issue.record("not finished: \(String(describing: model.preview?.content))")
            return
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
        model.closePreview(isLocal: false)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        stub.respond = { message in
            guard case .readArtifactChunk(_, let id, _, _) = message else { return [] }
            return [.artifactError(id: id, code: .refused, message: "sensitive files are never served")]
        }
        model.openPreview(items[3], sessionId: "s", isLocal: false)
        await finished(model, "preview")
        #expect(model.preview?.content == .failed("sensitive files are never served"))
        #expect(model.notice == nil)
    }

    @Test func aPreviewReplacedWhileLoadingIsDiscarded() async throws {
        defer { cleanup() }
        let model = makeModel()
        let items = ArtifactFixtures.items
        let (asked, asking) = AsyncStream.makeStream(of: ClientMessage.self)
        stub.respond = { message in
            asking.yield(message)
            return []
        }
        model.openPreview(items[0], sessionId: "s", isLocal: false)
        let loading = try #require(model.tasks["preview"])
        var requests = asked.makeAsyncIterator()
        let request = try #require(await requests.next())
        // The first preview's download finishes after the user moved on to another.
        model.preview = ArtifactsModel.Preview(artifact: items[3], content: .loading)
        guard case .readArtifactChunk(_, let id, _, _) = request else {
            Issue.record("the preview asked for \(request)")
            return
        }
        model.apply(.artifactChunk(id: id, offset: 0, data: Data("x".utf8), eof: true))
        await loading.value
        #expect(model.tasks["preview"] == nil)
        #expect(model.preview?.artifact == items[3])
        let previews = base.appendingPathComponent("previews/docs-site/notes")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: previews.path)) ?? []).isEmpty)
    }

    @Test func previewKindsFollowTheArtifactKind() {
        func kind(_ kind: ArtifactKind, directory: Bool = false) -> ArtifactPreviewKind? {
            ArtifactPreviewKind.of(ArtifactFixtures.item("x", kind: kind, size: 1, age: 0, directory: directory, origin: .pinned))
        }
        #expect(kind(.image) == .image)
        #expect(kind(.pdf) == .pdf)
        #expect(kind(.html) == .html)
        #expect(kind(.markdown) == .markdown)
        #expect(kind(.text) == .text)
        for other in [ArtifactKind.archive, .appBundle, .diskImage, .package, .other] {
            #expect(kind(other) == nil)
        }
        #expect(kind(.html, directory: true) == nil)
    }

    @Test func labels() {
        let now = ArtifactFixtures.now
        #expect(ArtifactText.age(now, now: now) == "just now")
        #expect(ArtifactText.age(now.addingTimeInterval(-300), now: now) == "5 min ago")
        #expect(ArtifactText.age(now.addingTimeInterval(-7_200), now: now) == "2 h ago")
        #expect(ArtifactText.age(now.addingTimeInterval(-200_000), now: now) == "2 d ago")
        #expect(ArtifactText.age(now.addingTimeInterval(60), now: now) == "just now")
        #expect(ArtifactText.folder("a.txt") == "project root")
        #expect(ArtifactText.folder("a/b/c.txt") == "a/b")
        for kind in ArtifactKind.allCases {
            #expect(!ArtifactText.symbol(kind).isEmpty)
        }
        #expect(ArtifactText.groups(ArtifactFixtures.items).map(\.origin) == [.pinned, .changedInGit, .buildOutput])
        #expect(ArtifactText.groups([]).isEmpty)
        #expect(ArtifactRow.detail(ArtifactFixtures.items[3], now: now) == "project root · 1 KB · 1 d ago")
    }

    @Test func appModelRoutesArtifactMessagesAndSends() {
        let model = AppModel()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.artifacts.refresh(sessionId: "s")
        #expect(sent.all == [.listArtifacts(sessionId: "s")])
        model.apply(.artifacts(sessionId: "s", items: ArtifactFixtures.items))
        #expect(model.artifacts.listings["s"]?.count == ArtifactFixtures.items.count)
    }

    // MARK: Views

    @Test func buttonPanelAndRowActions() {
        let app = AppModel()
        let sent = SentMessages()
        app.onSend = { sent.record($0) }
        let button = ArtifactsButton(model: app, sessionId: "s", projectName: "docs-site", isLocal: true)
        button.open()
        let panel = button.panel()
        panel.onClose()
        panel.refresh()
        app.artifacts.pinDraft = "a.txt"
        panel.pin()
        #expect(sent.all == [.listArtifacts(sessionId: "s"), .pinArtifact(sessionId: "s", relativePath: "a.txt")])

        let model = makeModel()
        let items = ArtifactFixtures.items
        let pinned = ArtifactRow(model: model, artifact: items[0], sessionId: "s", isLocal: true, now: ArtifactFixtures.now)
        pinned.togglePin()
        pinned.preview()
        #expect(model.preview != nil)
        ArtifactsPanel(model: model, sessionId: "s", projectName: "p", isLocal: true, now: ArtifactFixtures.now, onClose: {}).closePreview()
        #expect(model.preview == nil)
        pinned.download()
        let changed = ArtifactRow(model: model, artifact: items[1], sessionId: "s", isLocal: false, now: ArtifactFixtures.now)
        changed.togglePin()
        changed.revealDownloaded()
        model.transfers[items[1].id] = .done(URL(fileURLWithPath: "/tmp/report.html"))
        changed.revealDownloaded()
        changed.cancel()
        #expect(stub.sent == [
            .unpinArtifact(sessionId: "s", relativePath: "notes/plan.md"),
            .pinArtifact(sessionId: "s", relativePath: "src/report.html"),
        ])
        #expect(revealer.revealed.count == 2)
    }

    func panel(_ model: ArtifactsModel, isLocal: Bool = false) -> some View {
        ArtifactsPanel(model: model, sessionId: "s", projectName: "docs-site", isLocal: isLocal, now: ArtifactFixtures.now, onClose: {})
    }

    @Test func panelSnapshots() {
        let model = makeModel()
        model.apply(.artifacts(sessionId: "s", items: ArtifactFixtures.items))
        let items = ArtifactFixtures.items
        model.transfers = [
            items[4].id: .running(0.42),
            items[5].id: .done(URL(fileURLWithPath: "/tmp/x.dmg")),
            items[6].id: .failed("The host stopped answering"),
        ]
        model.notice = "sensitive files are never served"
        model.tasks = [:]
        assertAppearances(of: panel(model), size: ArtifactsPanel.size, named: "artifacts-panel")
        let local = makeModel()
        local.apply(.artifacts(sessionId: "s", items: Array(items.prefix(2))))
        assertAppearances(of: panel(local, isLocal: true), size: ArtifactsPanel.size, named: "artifacts-panel-local")
    }

    @Test func emptyAndLoadingPanels() {
        let model = makeModel()
        assertAppearances(of: panel(model), size: ArtifactsPanel.size, named: "artifacts-empty")
        model.refresh(sessionId: "s")
        assertAppearances(of: panel(model), size: ArtifactsPanel.size, named: "artifacts-loading")
    }

    @Test func previewSnapshots() throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { cleanup() }
        let text = base.appendingPathComponent("Package.swift")
        try Data("// swift-tools-version: 6.2\nlet package = Package(name: \"Docs\")\n".utf8).write(to: text)
        let markdown = base.appendingPathComponent("plan.md")
        try Data("# Plan\n\nShip the **docs** today.".utf8).write(to: markdown)
        let image = base.appendingPathComponent("dot.png")
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.setColor(.systemBlue, atX: 2, y: 2)
        try rep.representation(using: .png, properties: [:])!.write(to: image)
        let items = ArtifactFixtures.items
        let cases: [(ArtifactInfo, ArtifactsModel.PreviewContent, String)] = [
            (items[3], .ready(text), "artifact-preview-text"),
            (items[0], .ready(markdown), "artifact-preview-markdown"),
            (items[2], .ready(image), "artifact-preview-image"),
            (items[2], .ready(text), "artifact-preview-image-unreadable"),
            (items[1], .loading, "artifact-preview-loading"),
            (items[1], .failed("Too large to preview — download it instead"), "artifact-preview-failed"),
        ]
        for (artifact, content, name) in cases {
            let model = makeModel()
            model.preview = ArtifactsModel.Preview(artifact: artifact, content: content)
            assertAppearances(of: panel(model), size: ArtifactsPanel.size, named: name)
        }
        #expect(ArtifactPreviewBody.text(at: base.appendingPathComponent("missing")) == "")
    }

    @Test func pdfAndHTMLPreviewsRender() async throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { cleanup() }
        let pdf = base.appendingPathComponent("doc.pdf")
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let consumer = CGDataConsumer(data: data)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 10, y: 10, width: 50, height: 50))
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: pdf)
        let html = base.appendingPathComponent("a.html")
        try Data("<h1>Hi</h1>".utf8).write(to: html)
        let presented = PresentedDocuments()
        #expect(PDFPreview.pages(of: pdf).count == 1)
        #expect(PDFPreview.pages(of: html).isEmpty)
        for (kind, url) in [(ArtifactPreviewKind.pdf, pdf), (.pdf, html), (.html, html)] {
            let body = ArtifactPreviewBody(kind: kind, url: url, presenter: presented)
            let controller = NSHostingController(rootView: body.frame(width: 300, height: 300))
            controller.view.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
            controller.view.layoutSubtreeIfNeeded()
        }
        #expect(await waitUntil { presented.documents.count == 1 })
    }

    // MARK: HTML policy

    @Test func htmlIsLoadedWithoutScriptsOrNetwork() async throws {
        #expect(HTMLPreviewPolicy.document("<p>x</p>").hasPrefix(#"<meta http-equiv="Content-Security-Policy" content="default-src 'none';"#))
        #expect(HTMLPreviewPolicy.allows(URL(string: "about:blank")))
        #expect(!HTMLPreviewPolicy.allows(URL(string: "https://example.com")))
        #expect(!HTMLPreviewPolicy.allows(URL(string: "file:///etc/hosts")))
        #expect(!HTMLPreviewPolicy.allows(nil))
        let configuration = HTMLPreviewPolicy.configuration()
        #expect(!configuration.defaultWebpagePreferences.allowsContentJavaScript)
        #expect(!configuration.websiteDataStore.isPersistent)

        let presented = PresentedDocuments()
        let controller = HTMLPreviewController(presenter: presented)
        await controller.load("<p>never</p>", rules: { nil })
        #expect(presented.documents.isEmpty)
        #expect(await HTMLPreviewController.compiledRules() != nil)
        await controller.load("<p>shown</p>")
        #expect(presented.documents == [HTMLPreviewPolicy.document("<p>shown</p>")])
        _ = HTMLPreviewController()
        #expect(await controller.webView(controller.webView, decidePolicyFor: FakeNavigationAction(url: "about:blank")) == .allow)
        #expect(await controller.webView(controller.webView, decidePolicyFor: FakeNavigationAction(url: "https://example.com/x")) == .cancel)
    }
}

/// Records documents instead of loading them into WebKit.
@MainActor
final class PresentedDocuments: HTMLDocumentPresenting {
    private(set) var documents: [String] = []

    func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        documents.append(string)
        return nil
    }
}

/// A navigation to `url`, for the navigation policy.
final class FakeNavigationAction: WKNavigationAction {
    private let target: URLRequest

    init(url: String) {
        target = URLRequest(url: URL(string: url)!)
        super.init()
    }

    override var request: URLRequest { target }
}
