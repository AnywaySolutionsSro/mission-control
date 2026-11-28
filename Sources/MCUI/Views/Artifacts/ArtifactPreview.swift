import AppKit
import MCProtocol
import PDFKit
import SwiftUI

/// An open preview: a back button, the name, then the content by kind.
struct ArtifactPreviewView: View {
    let preview: ArtifactsModel.Preview
    let isLocal: Bool
    let onBack: () -> Void
    /// What the back button says: the panel's list, or "Close" in the conversation's sheet.
    var backTitle = "Artifacts"

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(spacing: Metrics.sm) {
                Button(action: onBack) {
                    PillLabel(title: backTitle, symbol: "chevron.left", key: nil)
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .keyboardShortcut(.cancelAction)
                Text(verbatim: preview.artifact.relativePath)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .flatLayer(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        }
    }

    @ViewBuilder private var content: some View {
        switch preview.content {
        case .loading:
            ProgressView().controlSize(.small)
        case .failed(let message):
            Text(verbatim: message).font(Typography.secondary).foregroundStyle(Palette.textSecondary)
        case .ready(let url):
            ArtifactPreviewBody(kind: ArtifactPreviewKind.of(preview.artifact), url: url)
        }
    }
}

/// The file drawn by kind: images with `NSImage`, PDFs with PDFKit, HTML in a locked-down
/// web view, Markdown through the conversation's renderer, anything else as monospaced text.
struct ArtifactPreviewBody: View {
    /// Text and HTML beyond this are cut (the preview is a glance, not an editor).
    static let maxTextBytes = 1 << 20
    static let unreadable = "This file cannot be shown"

    let kind: ArtifactPreviewKind?
    let url: URL
    var presenter: (any HTMLDocumentPresenting)?

    var body: some View {
        switch kind {
        case .image?:
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit().padding(Metrics.md)
            } else {
                Text(verbatim: Self.unreadable).foregroundStyle(Palette.textSecondary)
            }
        case .pdf?:
            PDFPreview(url: url)
        case .html?:
            HTMLPreview(html: Self.text(at: url), presenter: presenter)
        case .markdown?:
            ScrollView {
                AssistantText(text: Self.text(at: url)).padding(Metrics.lg).frame(maxWidth: .infinity, alignment: .leading)
            }
        case .text?, nil:
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: Self.text(at: url))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .padding(Metrics.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The file's first `maxTextBytes` as text (invalid UTF-8 repaired); "" when unreadable.
    static func text(at url: URL) -> String {
        let data = (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()
        return String(decoding: data.prefix(maxTextBytes), as: UTF8.self)
    }
}

/// A PDF as page images drawn by PDFKit (no `PDFView`: no live view, links or forms).
struct PDFPreview: View {
    static let maxPages = 100
    static let pageWidth: CGFloat = 1_200

    let pages: [NSImage]

    init(url: URL) {
        pages = Self.pages(of: url)
    }

    var body: some View {
        if pages.isEmpty {
            Text(verbatim: ArtifactPreviewBody.unreadable).foregroundStyle(Palette.textSecondary)
        } else {
            ScrollView {
                VStack(spacing: Metrics.md) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { _, page in
                        Image(nsImage: page).resizable().scaledToFit().shadow(color: Layers.shadowColor, radius: 4)
                    }
                }
                .padding(Metrics.md)
            }
        }
    }

    /// The first `maxPages` pages, `pageWidth` wide; none when the file is not a PDF.
    static func pages(of url: URL) -> [NSImage] {
        guard let document = PDFDocument(url: url) else { return [] }
        return (0..<min(document.pageCount, maxPages)).compactMap(document.page(at:)).map { page in
            let bounds = page.bounds(for: .mediaBox)
            let scale = pageWidth / max(bounds.width, 1)
            return page.thumbnail(of: CGSize(width: pageWidth, height: bounds.height * scale), for: .mediaBox)
        }
    }
}
