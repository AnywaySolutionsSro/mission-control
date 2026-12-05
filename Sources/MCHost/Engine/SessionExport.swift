import Darwin
import Foundation
import MCProtocol

/// "Export" (`SessionCommand.export`, spec §9 `/export`): the session's conversation as a
/// Markdown file in its project's own checkout, at `.octopod/exports/<name>.md`. Never in a
/// session's worktree, which goes when the session ends; an export left in one is moved to
/// the project before the worktree is removed (`SessionExport.rescue`).
///
/// - **Text.** Every string is the agent's or the user's, so each passes `TextSanitizer`
///   and is cut; the file is cut at `maxBytes`. Nothing is read from the agent's own files.
/// - **Not committed.** The first export writes `.octopod/.gitignore` with `*`.
/// - **Confined.** The folders are made one at a time under the checkout's real path, with
///   no symlink followed (`openat` with `O_NOFOLLOW`); an existing `.octopod` or `exports`
///   that is not a plain folder refuses the export. The file is new (`O_EXCL`): nothing is
///   ever replaced.
enum SessionExport {
    static let folder = ".octopod"
    static let subfolder = "exports"
    static let maxBytes = 4 << 20
    static let maxTextBytes = 64 * 1024
    static let maxSummaryLength = 200

    enum Failure: Error, Equatable {
        /// The checkout, or a folder on the way, is missing or not a plain folder.
        case folder
        /// The file could not be written.
        case write
    }

    // MARK: Rendering

    /// The conversation as Markdown: a heading, then each item in order.
    static func markdown(title: String, agent: AgentKind, items: [TimelineItem], at date: Date) -> String {
        let stamp = date.formatted(.iso8601)
        var text = "# " + TextSanitizer.plain(title, maxLength: maxSummaryLength) + "\n\n"
        text += "_Exported from Octopod on \(stamp)._\n"
        let speaker = agent == .codex ? "Codex" : "Claude"
        for item in items {
            guard let block = block(item, speaker: speaker) else { continue }
            guard text.utf8.count + block.utf8.count <= maxBytes else {
                text += "\n_The export stops here: the conversation is longer than an export holds._\n"
                break
            }
            text += block
        }
        return text
    }

    /// One item's section, or nil for a kind that has nothing to show.
    static func block(_ item: TimelineItem, speaker: String) -> String? {
        switch item.kind {
        case .userMessage(let text): "\n## You\n\n" + body(text) + "\n"
        case .assistantText(let text): "\n## \(speaker)\n\n" + body(text) + "\n"
        case .toolCall(let call):
            "\n- " + line(call.name) + ": " + line(call.summary) + " (" + call.status.rawValue + ")\n"
        case .plan(let steps):
            "\n**Plan**\n\n" + steps.map { "- [\($0.state == .done ? "x" : " ")] " + line($0.title) }.joined(separator: "\n") + "\n"
        case .notice(let text): "\n> " + line(text) + "\n"
        case .unknown: nil
        }
    }

    private static func body(_ text: String) -> String {
        TextSanitizer.multiline(text, maxBytes: maxTextBytes)
    }

    private static func line(_ text: String) -> String {
        TextSanitizer.plain(text, maxLength: maxSummaryLength)
    }

    /// `<UTC date and time>-<first 8 letters and digits of the session id>.md`.
    static func fileName(sessionId: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let id = sessionId.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }.prefix(8)
        return formatter.string(from: date) + "-" + String(String.UnicodeScalarView(id)) + ".md"
    }

    // MARK: Writing

    /// Writes `text` as `<checkout>/.octopod/exports/<name>` and returns the path relative
    /// to the checkout.
    static func write(
        _ text: String, name: String, checkout: String, bytes: (Int32, Data) -> Bool = SessionExport.writeAll
    ) -> Result<String, Failure> {
        guard let exports = exportsFolder(of: checkout) else { return .failure(.folder) }
        defer { close(exports) }
        let fd = openat(exports, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return .failure(.write) }
        defer { close(fd) }
        guard bytes(fd, Data(text.utf8)) else { return .failure(.write) }
        return .success(folder + "/" + subfolder + "/" + name)
    }

    /// `<checkout>/.octopod/exports`, made when missing (with `.octopod/.gitignore`), opened
    /// with no symlink followed; nil when it cannot be.
    static func exportsFolder(of checkout: String) -> Int32? {
        guard let root = TranscriptTailer.realPath(checkout) else { return nil }
        let base = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { return nil }
        defer { close(base) }
        guard let octopod = folder(folder, in: base) else { return nil }
        defer { close(octopod) }
        ignoreEverything(in: octopod)
        return folder(subfolder, in: octopod)
    }

    /// Writes all of `data` to `fd`; false when a write fails.
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }

    /// `.octopod/.gitignore` with `*`, made with the folder's first export, so an export is
    /// never committed by accident. An existing file is left as it is.
    private static func ignoreEverything(in folder: Int32) {
        let fd = openat(folder, ".gitignore", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        _ = writeAll(fd, Data("*\n".utf8))
        close(fd)
    }

    /// The folder `name` in `parent`, made when missing; never through a symlink.
    private static func folder(_ name: String, in parent: Int32) -> Int32? {
        if mkdirat(parent, name, 0o755) != 0, errno != EEXIST { return nil }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return fd >= 0 ? fd : nil
    }
}
