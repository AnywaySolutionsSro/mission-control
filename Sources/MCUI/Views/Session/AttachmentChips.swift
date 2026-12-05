import AppKit
import MCProtocol
import SwiftUI

/// What the composer does with attachments: take new ones, drop one.
struct AttachmentActions {
    let add: ([AttachmentCandidate]) -> Void
    let remove: (UUID) -> Void
}

/// The composer's attachments above its text: a wrapping row of flat chips.
struct AttachmentChipRow: View {
    let attachments: [ComposerAttachment]
    let onRemove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Metrics.sm) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment, onRemove: onRemove)
                }
            }
        }
        .scrollIndicators(.never)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Attachments")
    }
}

/// One attachment: a file shows a symbol, its name, and its size, progress or problem; an
/// image shows only its thumbnail; a refused or failed one is outlined in red. The × removes it.
struct AttachmentChip: View {
    let attachment: ComposerAttachment
    let onRemove: (UUID) -> Void

    static let thumbnailSize: CGFloat = 36
    static let imageSize: CGFloat = 60
    static let maxNameWidth: CGFloat = 150

    var hasProblem: Bool {
        switch attachment.state {
        case .refused, .failed: true
        case .ready, .uploading, .uploaded: false
        }
    }

    /// An image shows only its picture: its name lives in the tooltip and the accessibility label.
    var showsName: Bool { attachment.kind != .image }

    var body: some View {
        Group {
            if showsName { namedChip } else { imageChip }
        }
        .help(showsName ? attachment.caption : attachment.name + ", " + attachment.caption)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(attachment.name + ", " + attachment.caption)
    }

    private var namedChip: some View {
        HStack(spacing: Metrics.sm) {
            AttachmentThumbnail(attachment: attachment, size: Self.thumbnailSize)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: attachment.name)
                    .font(Typography.secondary.weight(.medium))
                    .foregroundStyle(Palette.textPrimary)
                    .truncationMode(.middle)
                Text(verbatim: attachment.caption)
                    .font(Typography.small)
                    .foregroundStyle(hasProblem ? Palette.danger : Palette.textSecondary)
                    .truncationMode(.tail)
            }
            .lineLimit(1)
            .frame(maxWidth: Self.maxNameWidth, alignment: .leading)
            removeButton(solid: false)
        }
        .padding(Metrics.xs + 2)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.rowRadius + 2, style: .continuous), fill: Palette.surface,
            stroke: hasProblem ? Palette.danger.opacity(0.6) : Palette.strokeStrong)
    }

    /// The thumbnail alone, with the × on its corner and a problem marked in red.
    private var imageChip: some View {
        AttachmentThumbnail(attachment: attachment, size: Self.imageSize)
            .overlay {
                if hasProblem {
                    RoundedRectangle(cornerRadius: Metrics.xs + 2, style: .continuous)
                        .strokeBorder(Palette.danger.opacity(0.8), lineWidth: 2)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.danger)
                }
            }
            .overlay(alignment: .topTrailing) { removeButton(solid: true).padding(Metrics.xxs) }
    }

    /// The ×; over a picture it has a solid backing so it reads on any image.
    private func removeButton(solid: Bool) -> some View {
        Button(action: remove) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 18, height: 18)
                .background(solid ? Palette.surface : Palette.neutralSoft, in: Circle())
                .overlay(Circle().strokeBorder(solid ? Palette.strokeStrong : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove " + attachment.name)
    }

    func remove() {
        onRemove(attachment.id)
    }
}

/// An attachment's picture: its thumbnail, else a symbol for its kind; a progress ring
/// while it uploads.
struct AttachmentThumbnail: View {
    let attachment: ComposerAttachment
    let size: CGFloat

    var image: NSImage? {
        attachment.thumbnail.flatMap(NSImage.init(data:))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.xs + 2, style: .continuous)
        ZStack {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: attachment.kind == .image ? "photo" : "doc")
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(Palette.textSecondary)
            }
            if case .uploading(let share) = attachment.state {
                Palette.canvas.opacity(0.55)
                ProgressView(value: share).progressViewStyle(.circular).controlSize(.small)
            }
        }
        .frame(width: size, height: size)
        .background(Palette.well)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        .accessibilityHidden(true)
    }
}

/// The paperclip beside the chips: opens the file picker.
struct AttachButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "paperclip")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 26, height: 26)
                .background(Palette.neutralSoft, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Attach files or images (or paste a screenshot)")
        .accessibilityLabel("Attach files")
    }
}

/// The thumbnails of a sent message's attachments, inside the user's bubble.
struct BubbleAttachments: View {
    let attachments: [ComposerAttachment]

    static let size: CGFloat = 96

    var body: some View {
        HStack(spacing: Metrics.sm) {
            ForEach(attachments) { attachment in
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    AttachmentThumbnail(attachment: attachment, size: Self.size)
                    Text(verbatim: attachment.name)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: Self.size, alignment: .leading)
                }
                .help(attachment.hostPath ?? attachment.name)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "Attachments: " + attachments.map(\.name).joined(separator: ", ")))
    }
}

/// Splits a sent message into its text and the attachments it names (lines that are the
/// host path of an attachment this client sent).
enum BubbleAttachmentMatch {
    static func split(_ text: String, known: [String: ComposerAttachment]) -> (text: String, attachments: [ComposerAttachment]) {
        guard !known.isEmpty else { return (text, []) }
        var lines: [Substring] = []
        var found: [ComposerAttachment] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let attachment = known[line.trimmingCharacters(in: .whitespaces)] {
                found.append(attachment)
            } else {
                lines.append(line)
            }
        }
        guard !found.isEmpty else { return (text, []) }
        let rest = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (rest, found)
    }
}
