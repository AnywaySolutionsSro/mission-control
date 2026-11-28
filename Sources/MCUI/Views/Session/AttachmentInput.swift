import AppKit
import UniformTypeIdentifiers

/// What a paste or drop offers the composer as attachments.
///
/// Files win (Finder puts both a file URL and its name as text). Image data is taken only
/// when there is no text: rich text copied from another app often carries a picture of
/// itself, and that paste must stay text. A screenshot copied with ⌘⇧⌃4 has no text.
enum AttachmentPasteboard {
    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.heic.identifier),
    ]

    static func candidates(in pasteboard: NSPasteboard) -> [AttachmentCandidate] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options)?.compactMap({ $0 as? URL }),
           !urls.isEmpty {
            return urls.map(AttachmentCandidate.file)
        }
        guard pasteboard.string(forType: .string) == nil,
              let type = pasteboard.availableType(from: imageTypes),
              let data = pasteboard.data(forType: type)
        else { return [] }
        return [.imageData(data)]
    }

    /// Whether `candidates(in:)` would find something, read from the types alone (cheap
    /// enough for every drag update).
    static func offersAttachments(_ pasteboard: NSPasteboard) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: options) { return true }
        return pasteboard.string(forType: .string) == nil && pasteboard.availableType(from: imageTypes) != nil
    }

    /// The drag types the editor accepts on top of its own.
    static let dragTypes: [NSPasteboard.PasteboardType] = [.fileURL] + imageTypes
}

/// Items dropped on the composer (outside its text view, which reads the drag pasteboard).
@MainActor
enum AttachmentDrop {
    static let types: [UTType] = [.fileURL, .image]

    static func candidates(from providers: [NSItemProvider]) async -> [AttachmentCandidate] {
        var found: [AttachmentCandidate] = []
        for provider in providers {
            if let candidate = await candidate(from: provider) {
                found.append(candidate)
            }
        }
        return found
    }

    static func candidate(from provider: NSItemProvider) async -> AttachmentCandidate? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return await fileURL(from: provider).map(AttachmentCandidate.file)
        }
        guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return nil }
        return await imageData(from: provider).map(AttachmentCandidate.imageData)
    }

    private static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    private static func imageData(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}
