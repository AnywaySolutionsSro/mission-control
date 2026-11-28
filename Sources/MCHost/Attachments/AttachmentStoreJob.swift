import Foundation
import MCProtocol

/// Stores one finished upload: reads its partial file, decodes and re-encodes an image,
/// writes the result into the session's folder and removes the partial file, whatever the
/// outcome. Runs off `AttachmentService`'s actor (`Configuration.conversions`).
struct StoreJob: Sendable {
    let uploadId: UUID
    let part: URL
    /// The client's name for the file.
    let name: String
    let folder: URL
    let formats: AttachmentImage.Formats
    let convert: @Sendable (Data, String, AttachmentImage.Formats) -> AttachmentImage.Verdict

    func run() -> ServerMessage {
        defer { try? FileManager.default.removeItem(at: part) }
        do {
            return try store()
        } catch {
            return AttachmentService.error(uploadId, .storageFailed, "The Studio couldn't store the attachment.")
        }
    }

    private func store() throws -> ServerMessage {
        let data = try Data(contentsOf: part)
        let stored: (data: Data, ext: String?, kind: AttachmentKind)
        switch convert(data, name, formats) {
        case .image(let encoded, let ext):
            stored = (encoded, ext, .image)
        case .file:
            // Only a name that is not an image's gets here, and `check` capped its size.
            stored = (data, nil, .file)
        case .refused(let code, let message):
            return AttachmentService.error(uploadId, code, message)
        }
        try AttachmentFiles.privateDirectory(folder)
        let target = folder.appendingPathComponent(AttachmentFiles.storedName(for: name, ext: stored.ext))
        try AttachmentFiles.writeNew(stored.data, to: target)
        return .attachmentStored(AttachmentStored(
            uploadId: uploadId, path: target.path, kind: stored.kind, sizeBytes: Int64(stored.data.count)))
    }
}
