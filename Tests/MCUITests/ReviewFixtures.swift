import Foundation
import MCProtocol
@testable import MCUI

/// Change lists, diffs and file chunks for the review's tests and snapshots.
enum ReviewFixtures {
    static let session = "s-9b10"

    static let files: [ChangedFile] = [
        ChangedFile(path: "Sources/Pairing/PairingGuide.swift", status: .modified, added: 14, removed: 6),
        ChangedFile(path: "docs/pairing.md", oldPath: "docs/pairing-old.md", status: .renamed, added: 2, removed: 2),
        ChangedFile(path: "Assets/logo.png", status: .modified, binary: true),
        ChangedFile(path: "Sources/Generated/Big.swift", status: .added, added: 48_000, removed: 0, tooLarge: true),
        ChangedFile(path: "Tests/OldTests.swift", status: .deleted, added: 0, removed: 31),
        ChangedFile(path: "notes/new\nline\u{1B}[31m.txt", status: .untracked),
    ]

    static func list(base: ReviewBase = .head, files: [ChangedFile] = files, total: Int? = nil, error: String? = nil) -> ChangeList {
        ChangeList(
            sessionId: session, base: base, baseCommit: error == nil ? "1a2b3c4d5e6f" : nil, files: files,
            totalFiles: total ?? files.count, error: error)
    }

    static let hunks: [DiffHunk] = [
        DiffHunk(oldStart: 12, oldCount: 6, newStart: 12, newCount: 7, section: "struct PairingGuide {", lines: [
            .init(kind: .context, text: "    let steps: [Step]"),
            .init(kind: .context, text: ""),
            .init(kind: .removed, text: "    func render() -> String {"),
            .init(kind: .added, text: "    func render(for host: Host) -> String {"),
            .init(kind: .added, text: "        // Pair over Tailscale first; fall back to the local network when the tailnet is unreachable."),
            .init(kind: .context, text: "        steps.map(\\.title).joined()"),
            .init(kind: .context, text: "    }"),
            .init(kind: .context, text: "}"),
        ]),
        DiffHunk(oldStart: 80, oldCount: 2, newStart: 81, newCount: 2, section: "", lines: [
            .init(kind: .removed, text: "let version = 1"),
            .init(kind: .added, text: "let version = 2"),
            .init(kind: .context, text: "// end"),
            .init(kind: .noNewline, text: " No newline at end of file"),
        ]),
    ]

    static func diff(_ path: String = files[0].path, base: ReviewBase = .head, hunks: [DiffHunk] = hunks,
                     binary: Bool = false, tooLarge: Bool = false, refusal: String? = nil, note: String? = nil) -> FileDiff {
        FileDiff(sessionId: session, path: path, base: base, hunks: hunks, binary: binary, tooLarge: tooLarge, refusal: refusal, note: note)
    }

    static func chunk(_ path: String, start: Int = 1, lines: [String], total: Int? = nil, size: Int = 100, refusal: String? = nil) -> FileChunk {
        FileChunk(sessionId: session, path: path, startLine: start, lines: lines, totalLines: total ?? lines.count, byteSize: size, refusal: refusal)
    }

    /// A typical model with the review open on `files`, the first file's diff loaded.
    @MainActor
    static func openModel(sent: SentMessages? = nil) -> AppModel {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: session)
        // From here on: opening the session also watches its timeline, which is not the review's.
        model.onSend = { sent?.record($0) }
        model.openReview(sessionId: session)
        model.apply(.changes(list()))
        model.apply(.fileDiff(diff()))
        return model
    }
}
