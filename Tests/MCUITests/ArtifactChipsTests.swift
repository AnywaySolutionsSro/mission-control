import AppKit
import MCClient
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

enum MentionFixtures {
    static let scratchpad = "/private/tmp/claude-501/-Users-me-code-site/10b9e52f-0a5e-45d6-b7c9-f5c75f2d93a2/scratchpad"
    static let lighthouse = ArtifactInfo(
        projectPath: scratchpad, relativePath: "unlighthouse/.unlighthouse/reports/lighthouse.html", kind: .html,
        sizeBytes: 182_000, modifiedAt: ArtifactFixtures.now.addingTimeInterval(-120), isDirectory: false, origin: .mentioned,
        root: .scratchpad)
    static let report = ArtifactFixtures.item("docs/report.md", kind: .markdown, size: 4_000, age: 60, origin: .mentioned)
    static let bundle = ArtifactFixtures.item("build/Site.app", kind: .appBundle, size: 9_000_000, age: 60, directory: true, origin: .buildOutput)
    static let text = """
    Done. The Lighthouse report is at /tmp/claude-501/-Users-me-code-site/10b9e52f-0a5e-45d6-b7c9-f5c75f2d93a2/scratchpad/unlighthouse/.unlighthouse/reports/lighthouse.html \
    and the summary in `docs/report.md`. The app is in ~/code/docs-site/build/Site.app.
    """
}

/// A2 on the client: chips for the files a message mentions (only those the host listed),
/// their Preview sheet and Download, and the Artifacts panel's "Mentioned" group.
@MainActor
@Suite(.snapshots(record: .missing))
struct ArtifactChipsTests {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-ui-chips-\(UUID().uuidString.prefix(8))")
    let stub = ArtifactHostStub()
    let revealer = RevealRecorder()

    func makeModel(items: [ArtifactInfo] = [MentionFixtures.lighthouse, MentionFixtures.report, MentionFixtures.bundle]) -> ArtifactsModel {
        let stub = stub
        let model = ArtifactsModel(
            downloadRoot: base.appendingPathComponent("Downloads"), previewRoot: base.appendingPathComponent("previews"),
            timing: .init(replyTimeout: .seconds(300), prepareTimeout: .seconds(300), retryDelay: .milliseconds(1), maxRetries: 0),
            revealer: revealer, send: { stub.handle($0) })
        stub.model = model
        model.apply(.artifacts(sessionId: "s-1", items: items))
        return model
    }

    @Test func chipsMatchListedFilesByAbsoluteHomeOrProjectPath() {
        let items = [MentionFixtures.lighthouse, MentionFixtures.report, MentionFixtures.bundle]
        #expect(MentionedArtifacts.matches(in: MentionFixtures.text, items: items) == items)
        #expect(MentionedArtifacts.matches(in: MentionFixtures.text + " docs/report.md again", items: items).count == 3)
        // A scratchpad file is never matched by a project-relative path.
        #expect(MentionedArtifacts.matches(in: "unlighthouse/.unlighthouse/reports/lighthouse.html", items: items).isEmpty)
        #expect(MentionedArtifacts.matches(in: "/etc/x/hosts.txt nothing/here.md", items: items).isEmpty)
        #expect(MentionedArtifacts.names(MentionFixtures.lighthouse, MentionFixtures.scratchpad + "/unlighthouse/.unlighthouse/reports/lighthouse.html"))
    }

    @Test func aMessageWithUnlistedPathsListsAgainAtMostEveryTenSeconds() {
        let model = makeModel(items: [])
        let now = ArtifactFixtures.now
        model.refreshForMentions(in: "nothing to see", sessionId: "s-1", now: now)
        #expect(stub.sent.isEmpty)
        model.refreshForMentions(in: "wrote out/new.pdf", sessionId: "s-1", now: now)
        model.refreshForMentions(in: "wrote out/new.pdf", sessionId: "s-1", now: now.addingTimeInterval(5))
        #expect(stub.sent == [.listArtifacts(sessionId: "s-1")])
        model.refreshForMentions(in: "wrote out/new.pdf", sessionId: "s-1", now: now.addingTimeInterval(11))
        #expect(stub.sent.count == 2)
        // Everything mentioned has a chip: nothing to ask.
        let listed = makeModel()
        listed.refreshForMentions(in: "see docs/report.md", sessionId: "s-1", now: now)
        #expect(stub.sent.count == 2)
    }

    @Test func chipActionsPreviewInlineAndDownload() async throws {
        let model = makeModel()
        let context = ArtifactMentionContext(model: model, sessionId: "s-1", isLocal: true)
        let chip = ArtifactChip(context: context, artifact: MentionFixtures.report)
        chip.preview()
        #expect(model.preview?.isInline == true)
        let host = ArtifactMentionsHost(model: model, sessionId: "s-1", isLocal: true)
        #expect(host.isPreviewing.wrappedValue)
        #expect(renderPNG(NSHostingController(rootView: host.sheet()), size: ArtifactsPanel.size) != nil)
        host.isPreviewing.wrappedValue = true
        #expect(model.preview != nil)
        host.isPreviewing.wrappedValue = false
        #expect(model.preview == nil)
        #expect(renderPNG(NSHostingController(rootView: host.sheet()), size: ArtifactsPanel.size) != nil)
        // The panel's own preview is not the conversation's.
        model.openPreview(MentionFixtures.report, sessionId: "s-1", isLocal: true)
        #expect(!host.isPreviewing.wrappedValue)
        chip.download()
        #expect(revealer.revealed == [[URL(fileURLWithPath: "/Users/me/code/docs-site/docs/report.md")]])
        chip.revealDownloaded()
        #expect(revealer.revealed.count == 1)
        model.transfers[MentionFixtures.report.id] = .done(URL(fileURLWithPath: "/tmp/r.md"))
        chip.revealDownloaded()
        #expect(revealer.revealed.last == [URL(fileURLWithPath: "/tmp/r.md")])
    }

    @Test func theChips() {
        let model = makeModel()
        model.transfers[MentionFixtures.bundle.id] = .running(0.4)
        model.transfers[MentionFixtures.report.id] = .failed("The host stopped answering")
        let row = TimelineRow.assistant(id: "a", at: ArtifactFixtures.now, text: MentionFixtures.text)
        let view = Canvas(alignment: .topLeading) {
            TimelineRowView(row: row).artifactMentions(model, sessionId: "s-1", isLocal: false)
        }
        assertAppearances(of: view, size: CGSize(width: 880, height: 300), named: "artifact-chips")
    }

    @Test func theChipsOnTheStudio() {
        let model = makeModel()
        model.transfers[MentionFixtures.lighthouse.id] = .done(URL(fileURLWithPath: "/tmp/l.html"))
        let context = ArtifactMentionContext(model: model, sessionId: "s-1", isLocal: true)
        let view = Canvas(alignment: .topLeading) {
            ArtifactChipRow(context: context, items: [MentionFixtures.lighthouse, MentionFixtures.report])
        }
        assertAppearances(of: view, size: CGSize(width: 880, height: 140), named: "artifact-chips-local")
    }

    @Test func thePanelListsMentionedFilesFirstWithoutPinsForTheScratchpad() {
        let model = makeModel(items: [MentionFixtures.lighthouse, MentionFixtures.report] + ArtifactFixtures.items.prefix(2))
        let panel = ArtifactsPanel(model: model, sessionId: "s-1", projectName: "docs-site", isLocal: false, now: ArtifactFixtures.now, onClose: {})
        assertAppearances(of: panel, size: ArtifactsPanel.size, named: "artifacts-panel-mentioned")
        #expect(ArtifactText.folder("a.html", root: .scratchpad) == "scratchpad")
        #expect(ArtifactText.folder("x/a.html", root: .scratchpad) == "scratchpad/x")
        #expect(ArtifactText.title(.mentioned) == "Mentioned in the conversation")
    }
}
