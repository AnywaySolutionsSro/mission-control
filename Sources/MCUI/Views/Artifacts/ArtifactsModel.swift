import AppKit
import Foundation
import MCClient
import MCProtocol
import Observation

/// Shows files in Finder: `NSWorkspace` as is, a recorder in tests (which never open Finder).
@MainActor
public protocol ArtifactRevealing: AnyObject {
    func activateFileViewerSelecting(_ fileURLs: [URL])
}

extension NSWorkspace: ArtifactRevealing {}

/// What the preview sheet draws for an artifact; nil when it cannot be previewed.
enum ArtifactPreviewKind: Equatable {
    case image, pdf, html, markdown, text

    static func of(_ artifact: ArtifactInfo) -> ArtifactPreviewKind? {
        guard !artifact.isDirectory else { return nil }
        switch artifact.kind {
        case .image: return .image
        case .pdf: return .pdf
        case .html: return .html
        case .markdown: return .markdown
        case .text: return .text
        case .archive, .appBundle, .diskImage, .package, .other: return nil
        }
    }
}

/// The Artifacts panel's state: listings per session, downloads with progress, the open
/// preview. On the Studio itself (`isLocal`), files are revealed and previewed in place.
@MainActor
@Observable
public final class ArtifactsModel {
    public enum Transfer: Equatable, Sendable {
        case running(Double)
        case done(URL)
        case failed(String)
    }

    public enum PreviewContent: Equatable, Sendable {
        case loading
        case ready(URL)
        case failed(String)
    }

    public struct Preview: Equatable, Identifiable, Sendable {
        public let artifact: ArtifactInfo
        public var content: PreviewContent
        /// Opened from a chip in the conversation (its own sheet), not in the panel.
        public var isInline = false
        public var id: String { artifact.id }
    }

    /// Larger files are downloaded, not previewed.
    public static let maxPreviewBytes: Int64 = 50 << 20

    public internal(set) var listings: [String: [ArtifactInfo]] = [:]
    public internal(set) var loading: Set<String> = []
    public internal(set) var transfers: [String: Transfer] = [:]
    public internal(set) var preview: Preview?
    /// The last refusal from the host (shown under the list).
    public internal(set) var notice: String?
    public var pinDraft = ""
    /// When each session was last listed for paths its messages mention (A2).
    @ObservationIgnored var mentionRefreshes: [String: Date] = [:]

    @ObservationIgnored let send: @MainActor @Sendable (ClientMessage) -> Void
    @ObservationIgnored let downloader: ArtifactDownloader
    @ObservationIgnored let previewDownloader: ArtifactDownloader
    @ObservationIgnored let revealer: any ArtifactRevealing
    @ObservationIgnored var tasks: [String: Task<Void, Never>] = [:]

    public init(
        downloadRoot: URL,
        previewRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("mc-artifact-previews"),
        timing: ArtifactDownloader.Timing = .init(),
        extractor: any ArchiveExtracting = DittoExtractor(),
        revealer: any ArtifactRevealing = NSWorkspace.shared,
        send: @escaping @MainActor @Sendable (ClientMessage) -> Void
    ) {
        self.send = send
        self.revealer = revealer
        let relay: ArtifactDownloader.Send = { message in
            await MainActor.run { send(message) }
        }
        downloader = ArtifactDownloader(root: downloadRoot, timing: timing, extractor: extractor, send: relay)
        previewDownloader = ArtifactDownloader(root: previewRoot, timing: timing, extractor: extractor, send: relay)
    }

    // MARK: Host messages

    public func apply(_ message: ServerMessage) {
        switch message {
        case .artifacts(let sessionId, let items):
            // Only what changed is written: a listing answered the same (the chips' refresh
            // every `MentionedArtifacts.refreshInterval` while the user reads) redraws no
            // row of the conversation (FEEL3).
            if listings[sessionId] != items {
                listings[sessionId] = items
            }
            if loading.contains(sessionId) {
                loading.remove(sessionId)
            }
            if notice != nil {
                notice = nil
            }
        case .artifactError(let id, let code, let text) where Self.noticeCodes.contains(code) && isIdle(id):
            notice = CardText.plain(text, maxLength: AppModel.Limits.toast)
        default:
            break
        }
        let downloaders = [downloader, previewDownloader]
        Task {
            for downloader in downloaders {
                await downloader.receive(message)
            }
        }
    }

    /// Refusals shown as the panel's notice (a pin or a listing); transfer errors are the
    /// transfer's own.
    static let noticeCodes: Set<ArtifactErrorCode> = [.refused, .notFound, .tooLarge]

    private func isIdle(_ id: String) -> Bool {
        tasks[id] == nil && preview?.id != id
    }

    // MARK: Intents

    public func refresh(sessionId: String) {
        if !loading.contains(sessionId) {
            loading.insert(sessionId)
        }
        send(.listArtifacts(sessionId: sessionId))
    }

    public func pin(_ relativePath: String, sessionId: String) {
        let path = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        notice = nil
        send(.pinArtifact(sessionId: sessionId, relativePath: path))
    }

    public func pinDrafted(sessionId: String) {
        pin(pinDraft, sessionId: sessionId)
        pinDraft = ""
    }

    public func unpin(_ relativePath: String, sessionId: String) {
        send(.unpinArtifact(sessionId: sessionId, relativePath: relativePath))
    }

    /// The file on this Mac (local role only).
    static func localURL(of artifact: ArtifactInfo) -> URL {
        URL(fileURLWithPath: artifact.projectPath).appendingPathComponent(artifact.relativePath)
    }

    /// Downloads to `~/Downloads/Octopod/…`; on the Studio, reveals it instead.
    public func download(_ artifact: ArtifactInfo, sessionId: String, isLocal: Bool) {
        guard !isLocal else {
            revealer.activateFileViewerSelecting([Self.localURL(of: artifact)])
            return
        }
        guard tasks[artifact.id] == nil else { return }
        transfers[artifact.id] = .running(0)
        let downloader = downloader
        let id = artifact.id
        tasks[id] = Task {
            let result = await Self.run(downloader, artifact, sessionId) { fraction in
                Task { @MainActor in self.progress(id, fraction) }
            }
            self.finish(id, result)
        }
    }

    public func cancel(_ artifactId: String) {
        tasks[artifactId]?.cancel()
    }

    public func reveal(_ url: URL) {
        revealer.activateFileViewerSelecting([url])
    }

    func progress(_ id: String, _ fraction: Double) {
        guard case .running = transfers[id] else { return }
        transfers[id] = .running(fraction)
    }

    private func finish(_ id: String, _ result: Result<URL, any Error>) {
        tasks[id] = nil
        switch result {
        case .success(let url): transfers[id] = .done(url)
        case .failure(is CancellationError): transfers[id] = nil
        case .failure(let error): transfers[id] = .failed(Self.describe(error))
        }
    }

    nonisolated static func run(
        _ downloader: ArtifactDownloader, _ artifact: ArtifactInfo, _ sessionId: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async -> Result<URL, any Error> {
        do {
            return .success(try await downloader.download(artifact, sessionId: sessionId) { progress($0.fraction) })
        } catch {
            return .failure(error)
        }
    }

    static func describe(_ error: any Error) -> String {
        switch error as? ArtifactTransferError {
        case .host(_, let text)?: CardText.plain(text, maxLength: AppModel.Limits.toast)
        case .checksumMismatch?: "Checksum mismatch, download again"
        case .unsafeArchive?: "The bundle archive was refused as unsafe"
        case .timedOut?, .notConnected?, .tooManyRetries?: "The host stopped answering"
        default: "Download failed"
        }
    }

    // MARK: Preview

    /// `inline`: opened from a conversation chip, shown in the conversation's own sheet.
    public func openPreview(_ artifact: ArtifactInfo, sessionId: String, isLocal: Bool, inline: Bool = false) {
        guard ArtifactPreviewKind.of(artifact) != nil else { return }
        defer { preview?.isInline = inline }
        guard artifact.sizeBytes <= Self.maxPreviewBytes else {
            preview = Preview(artifact: artifact, content: .failed("Too large to preview — download it instead"))
            return
        }
        guard !isLocal else {
            preview = Preview(artifact: artifact, content: .ready(Self.localURL(of: artifact)))
            return
        }
        preview = Preview(artifact: artifact, content: .loading)
        let downloader = previewDownloader
        tasks["preview"]?.cancel()
        tasks["preview"] = Task {
            let result = await Self.run(downloader, artifact, sessionId) { _ in }
            self.previewLoaded(artifact.id, result)
        }
    }

    private func previewLoaded(_ id: String, _ result: Result<URL, any Error>) {
        tasks["preview"] = nil
        guard preview?.id == id else {
            if case .success(let url) = result { try? FileManager.default.removeItem(at: url) }
            return
        }
        switch result {
        case .success(let url): preview?.content = .ready(url)
        case .failure(let error): preview?.content = .failed(Self.describe(error))
        }
    }

    /// Closes the sheet; a downloaded preview copy is deleted.
    public func closePreview(isLocal: Bool) {
        tasks["preview"]?.cancel()
        if !isLocal, case .ready(let url)? = preview?.content {
            try? FileManager.default.removeItem(at: url)
        }
        preview = nil
    }
}
