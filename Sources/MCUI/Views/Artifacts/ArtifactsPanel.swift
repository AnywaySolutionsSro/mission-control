import MCProtocol
import SwiftUI

/// Opens the Artifacts panel (a sheet) for one session. Placed in the session header.
struct ArtifactsButton: View {
    let model: AppModel
    let sessionId: String
    let projectName: String
    let isLocal: Bool
    @State private var isShowing = false

    var body: some View {
        // Icon only: the session header is already full at narrow widths.
        Button(action: open) {
            Image(systemName: "shippingbox").font(.system(size: 12, weight: .bold))
        }
        .buttonStyle(PillStyle(kind: .outline))
        .help("Artifacts: files this session made or changed, build outputs and pinned files")
        .accessibilityLabel(Text(verbatim: "Artifacts"))
        .sheet(isPresented: $isShowing, content: panel)
    }

    func open() {
        isShowing = true
    }

    func panel() -> ArtifactsPanel {
        ArtifactsPanel(
            model: model.artifacts, sessionId: sessionId, projectName: projectName, isLocal: isLocal, now: model.now,
            onClose: { isShowing = false })
    }
}

/// The session's artifacts grouped by origin, with Preview, Download (Reveal on the
/// Studio) and Pin; a preview replaces the list while it is open.
struct ArtifactsPanel: View {
    static let size = CGSize(width: 640, height: 540)

    @Bindable var model: ArtifactsModel
    let sessionId: String
    let projectName: String
    let isLocal: Bool
    let now: Date
    let onClose: () -> Void

    var items: [ArtifactInfo] { model.listings[sessionId] ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            if let preview = model.preview {
                ArtifactPreviewView(preview: preview, isLocal: isLocal, onBack: closePreview)
            } else {
                header
                list
                if let notice = model.notice {
                    Label {
                        Text(verbatim: notice)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(Typography.small)
                    .foregroundStyle(Palette.danger)
                }
                pinField
            }
        }
        .padding(Metrics.lg)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Palette.canvas)
        .onAppear(perform: refresh)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: "Artifacts").font(Typography.title).foregroundStyle(Palette.textPrimary)
            Text(verbatim: projectName).font(Typography.secondary).foregroundStyle(Palette.textSecondary).lineLimit(1)
            Spacer()
            Button(action: refresh) {
                PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            Button(action: onClose) {
                PillLabel(title: "Done", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var list: some View {
        if items.isEmpty {
            Text(verbatim: model.loading.contains(sessionId) ? "Looking for artifacts…" : Self.emptyText)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    ForEach(ArtifactText.groups(items), id: \.origin) { group in
                        SectionLabel(title: ArtifactText.title(group.origin)).padding(.top, Metrics.sm)
                        ForEach(group.items) { artifact in
                            ArtifactRow(
                                model: model, artifact: artifact, sessionId: sessionId, isLocal: isLocal, now: now)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    static let emptyText = "Nothing yet. Files this session creates or changes, build outputs and pinned files show up here."

    private var pinField: some View {
        HStack(spacing: Metrics.sm) {
            TextField("Pin a file in the project (relative path)", text: $model.pinDraft)
                .textFieldStyle(.plain)
                .font(Typography.mono)
                .padding(.horizontal, Metrics.md)
                .frame(height: Metrics.controlHeight)
                .flatLayer(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
                .onSubmit(pin)
            Button(action: pin) {
                PillLabel(title: "Pin", symbol: "pin", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .disabled(model.pinDraft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    func refresh() {
        model.refresh(sessionId: sessionId)
    }

    func pin() {
        model.pinDrafted(sessionId: sessionId)
    }

    func closePreview() {
        model.closePreview(isLocal: isLocal)
    }
}

/// One artifact: kind icon, name, folder, size and age, the transfer's state and actions.
struct ArtifactRow: View {
    let model: ArtifactsModel
    let artifact: ArtifactInfo
    let sessionId: String
    let isLocal: Bool
    let now: Date

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: ArtifactText.symbol(artifact.kind))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.accent)
                .frame(width: Metrics.sidebarIconWidth)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: artifact.name)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: Self.detail(artifact, now: now))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Metrics.sm)
            transfer
            actions
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }

    static func detail(_ artifact: ArtifactInfo, now: Date) -> String {
        [ArtifactText.folder(artifact.relativePath, root: artifact.root), ArtifactText.size(artifact.sizeBytes), ArtifactText.age(artifact.modifiedAt, now: now)]
            .joined(separator: " · ")
    }

    @ViewBuilder private var transfer: some View {
        switch model.transfers[artifact.id] {
        case .running(let fraction)?:
            ProgressView(value: fraction).frame(width: 80)
            iconButton("xmark", help: "Cancel the download", action: cancel)
        case .done?:
            iconButton("magnifyingglass", help: "Show the download in Finder", action: revealDownloaded)
        case .failed(let message)?:
            Text(verbatim: message).font(Typography.small).foregroundStyle(Palette.danger).lineLimit(1)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        if ArtifactPreviewKind.of(artifact) != nil {
            iconButton("eye", help: "Preview", action: preview)
        }
        iconButton(isLocal ? "folder" : "arrow.down.circle", help: isLocal ? "Show in Finder" : "Download to this Mac", action: download)
        // Only project paths are pinned.
        if !artifact.isInScratchpad {
            iconButton(artifact.origin == .pinned ? "pin.slash" : "pin", help: artifact.origin == .pinned ? "Unpin" : "Pin", action: togglePin)
        }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(Text(verbatim: help))
    }

    func preview() {
        model.openPreview(artifact, sessionId: sessionId, isLocal: isLocal)
    }

    func download() {
        model.download(artifact, sessionId: sessionId, isLocal: isLocal)
    }

    func cancel() {
        model.cancel(artifact.id)
    }

    func revealDownloaded() {
        guard case .done(let url)? = model.transfers[artifact.id] else { return }
        model.reveal(url)
    }

    func togglePin() {
        if artifact.origin == .pinned {
            model.unpin(artifact.relativePath, sessionId: sessionId)
        } else {
            model.pin(artifact.relativePath, sessionId: sessionId)
        }
    }
}
