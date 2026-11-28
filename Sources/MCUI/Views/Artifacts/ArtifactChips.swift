import Foundation
import MCProtocol
import SwiftUI

/// A2: files an assistant message mentions, matched against the session's artifact listing.
/// Only what the host listed (and so checked: inside the project or the session's own
/// scratchpad, no symlink escape, no secret) ever gets a chip.
enum MentionedArtifacts {
    /// How often a session is listed again for paths that have no chip yet.
    static let refreshInterval: TimeInterval = 10

    /// The listed artifacts `text` mentions, in order of mention, each once.
    static func matches(in text: String, items: [ArtifactInfo]) -> [ArtifactInfo] {
        var found: [ArtifactInfo] = []
        for mention in MentionedPaths.extract(from: text) {
            if let item = items.first(where: { names($0, mention) }), !found.contains(item) {
                found.append(item)
            }
        }
        return found
    }

    /// Whether `mention` names `item`: by its absolute path (`/tmp` and `/private/tmp`
    /// alike), by its end for a `~/` path, or by its project-relative path.
    static func names(_ item: ArtifactInfo, _ mention: String) -> Bool {
        let absolute = item.projectPath + "/" + item.relativePath
        let forms = [absolute, absolute.hasPrefix("/private/") ? String(absolute.dropFirst("/private".count)) : absolute]
        if mention.hasPrefix("~/") { return forms.contains { $0.hasSuffix(mention.dropFirst()) } }
        if mention.hasPrefix("/") { return forms.contains(mention) }
        return !item.isInScratchpad && item.relativePath == mention
    }
}

extension ArtifactsModel {
    /// The chips for one message.
    func mentioned(in text: String, sessionId: String) -> [ArtifactInfo] {
        MentionedArtifacts.matches(in: text, items: listings[sessionId] ?? [])
    }

    /// Lists the session again when `text` mentions a path that has no chip yet, at most
    /// once per `refreshInterval` (a file the agent just wrote shows up on the next listing).
    func refreshForMentions(in text: String, sessionId: String, now: Date = Date()) {
        let mentions = MentionedPaths.extract(from: text)
        guard mentions.count > mentioned(in: text, sessionId: sessionId).count else { return }
        if let last = mentionRefreshes[sessionId], now.timeIntervalSince(last) < MentionedArtifacts.refreshInterval { return }
        mentionRefreshes[sessionId] = now
        refresh(sessionId: sessionId)
    }
}

/// What the conversation's chips need: the artifacts, the session, and where the host runs.
struct ArtifactMentionContext {
    let model: ArtifactsModel
    let sessionId: String
    let isLocal: Bool
}

extension EnvironmentValues {
    @Entry var artifactMentions: ArtifactMentionContext?
}

extension View {
    /// Chips under the assistant's messages for the files they mention, and the sheet their
    /// previews open in.
    func artifactMentions(_ model: ArtifactsModel, sessionId: String, isLocal: Bool) -> some View {
        modifier(ArtifactMentionsHost(model: model, sessionId: sessionId, isLocal: isLocal))
    }
}

struct ArtifactMentionsHost: ViewModifier {
    let model: ArtifactsModel
    let sessionId: String
    let isLocal: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.artifactMentions, ArtifactMentionContext(model: model, sessionId: sessionId, isLocal: isLocal))
            .sheet(isPresented: isPreviewing, content: sheet)
    }

    /// Only a preview opened from a chip: the panel shows its own inside its sheet.
    var isPreviewing: Binding<Bool> {
        Binding(get: { model.preview?.isInline == true }, set: { if !$0 { close() } })
    }

    @ViewBuilder func sheet() -> some View {
        if let preview = model.preview {
            ArtifactPreviewView(preview: preview, isLocal: isLocal, onBack: close, backTitle: "Close")
                .padding(Metrics.lg)
                .frame(width: ArtifactsPanel.size.width, height: ArtifactsPanel.size.height, alignment: .topLeading)
                .background(Palette.canvas)
        }
    }

    func close() {
        model.closePreview(isLocal: isLocal)
    }
}

/// The chips under one assistant message: nothing outside a session view, or when the
/// message mentions no listed file.
struct MentionedArtifactChips: View {
    let text: String
    @Environment(\.artifactMentions) private var context

    var body: some View {
        if let context {
            ArtifactChipRow(context: context, items: context.model.mentioned(in: text, sessionId: context.sessionId))
                .task(id: text) { context.model.refreshForMentions(in: text, sessionId: context.sessionId) }
        }
    }
}

struct ArtifactChipRow: View {
    let context: ArtifactMentionContext
    let items: [ArtifactInfo]

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                ForEach(items) { ArtifactChip(context: context, artifact: $0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// One mentioned file: its kind and name, then Preview and Download (Show in Finder on the
/// Studio), with the download's progress.
struct ArtifactChip: View {
    let context: ArtifactMentionContext
    let artifact: ArtifactInfo

    var model: ArtifactsModel { context.model }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: ArtifactText.symbol(artifact.kind))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.accent)
            Text(verbatim: artifact.name)
                .font(Typography.mono.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: ArtifactText.folder(artifact.relativePath, root: artifact.root))
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.head)
            transfer
            if ArtifactPreviewKind.of(artifact) != nil {
                chipButton("Preview", symbol: "eye", action: preview)
            }
            chipButton(context.isLocal ? "Show in Finder" : "Download", symbol: context.isLocal ? "folder" : "arrow.down.circle", action: download)
        }
        .padding(.leading, Metrics.md)
        .padding(.trailing, Metrics.xs)
        .frame(height: Metrics.controlHeight)
        .flatLayer(Capsule())
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "File " + artifact.name))
    }

    @ViewBuilder private var transfer: some View {
        switch model.transfers[artifact.id] {
        case .running(let fraction)?:
            ProgressView(value: fraction).frame(width: 60)
        case .done?:
            chipButton("Show download", symbol: "magnifyingglass", action: revealDownloaded)
        case .failed(let message)?:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Palette.danger)
                .help(message)
        case nil:
            EmptyView()
        }
    }

    private func chipButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, Metrics.sm)
                .frame(height: Metrics.controlHeight - 6)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
    }

    func preview() {
        model.openPreview(artifact, sessionId: context.sessionId, isLocal: context.isLocal, inline: true)
    }

    func download() {
        model.download(artifact, sessionId: context.sessionId, isLocal: context.isLocal)
    }

    func revealDownloaded() {
        guard case .done(let url)? = model.transfers[artifact.id] else { return }
        model.reveal(url)
    }
}
