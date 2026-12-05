import Foundation
import MCProtocol

/// Labels for the Artifacts panel.
enum ArtifactText {
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// `just now`, `5 min ago`, `3 h ago`, `2 d ago`.
    static func age(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3_600: return "\(Int(seconds / 60)) min ago"
        case ..<86_400: return "\(Int(seconds / 3_600)) h ago"
        default: return "\(Int(seconds / 86_400)) d ago"
        }
    }

    /// The folder part of the path, or "project root"; a scratchpad path starts "scratchpad".
    static func folder(_ relativePath: String, root: ArtifactRoot? = nil) -> String {
        let folder = (relativePath as NSString).deletingLastPathComponent
        guard root != .scratchpad else { return folder.isEmpty ? "scratchpad" : "scratchpad/" + folder }
        return folder.isEmpty ? "project root" : folder
    }

    static func symbol(_ kind: ArtifactKind) -> String {
        switch kind {
        case .html: "globe"
        case .pdf: "doc.richtext"
        case .image: "photo"
        case .markdown: "text.document"
        case .text: "doc.plaintext"
        case .archive: "archivebox"
        case .appBundle: "app.dashed"
        case .diskImage: "externaldrive"
        case .package: "shippingbox"
        case .other: "doc"
        }
    }

    static func title(_ origin: ArtifactOrigin) -> String {
        switch origin {
        case .pinned: "Pinned"
        case .changedInGit: "Changed in this project"
        case .buildOutput: "Build outputs"
        case .mentioned: "Mentioned in the conversation"
        }
    }

    /// The listing grouped by origin, in display order, empty groups left out.
    static func groups(_ items: [ArtifactInfo]) -> [(origin: ArtifactOrigin, items: [ArtifactInfo])] {
        [ArtifactOrigin.pinned, .mentioned, .changedInGit, .buildOutput].compactMap { origin in
            let group = items.filter { $0.origin == origin }
            return group.isEmpty ? nil : (origin, group)
        }
    }
}
