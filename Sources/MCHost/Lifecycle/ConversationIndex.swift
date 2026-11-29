import Darwin
import Foundation
import MCProtocol

/// The saved conversations of one project, for "Resume": Claude transcripts in
/// `~/.claude/projects/<dir>/<uuid>.jsonl` and Codex rollouts in
/// `~/.codex/sessions/Y/M/D/rollout-…-<uuid>.jsonl`. Only metadata and the first prompt
/// are read, from a bounded head of each file; nothing is followed through a symlink.
struct ConversationIndex: Sendable {
    /// A conversation id as the agents write it: a UUID, lowercased. Nil for anything else.
    static func conversationId(_ raw: String) -> String? {
        guard raw.utf8.count == 36, let uuid = UUID(uuidString: raw) else { return nil }
        return uuid.uuidString.lowercased()
    }

    let home: String

    static let maxItems = 20
    static let maxPromptCharacters = 200
    /// Bytes read from the start of a file to find its first prompt.
    static let headBytes = 262_144
    /// Directory entries looked at per directory.
    static let maxEntries = 5_000
    /// Codex rollout files opened per listing (they are spread over day directories).
    static let maxRolloutsOpened = 400

    func list(projectPath: String) -> [ConversationSummary] {
        let all = claude(projectPath: projectPath) + codex(projectPath: projectPath)
        return Array(all.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(Self.maxItems * 2))
    }

    func contains(agent: AgentKind, projectPath: String, id: String) -> Bool {
        let listed = agent == .codex ? codex(projectPath: projectPath) : claude(projectPath: projectPath)
        return listed.contains { $0.id == id }
    }

    // MARK: Claude

    /// Claude Code's directory name for a project: every non-alphanumeric byte becomes `-`.
    static func claudeDirectoryName(_ projectPath: String) -> String {
        String(projectPath.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        })
    }

    func claude(projectPath: String) -> [ConversationSummary] {
        let directory = home + "/.claude/projects/" + Self.claudeDirectoryName(projectPath)
        let files = Self.entries(of: directory).compactMap { name -> (String, String)? in
            guard name.hasSuffix(".jsonl"), let id = ConversationIndex.conversationId(String(name.dropLast(6))) else {
                return nil
            }
            return (id, directory + "/" + name)
        }
        let dated = files.compactMap { id, path in Self.modified(path).map { (id, path, $0) } }
        return dated.sorted { $0.2 > $1.2 }.prefix(Self.maxItems).map { id, path, modified in
            ConversationSummary(
                id: id, agent: .claude, firstPrompt: Self.firstLine(in: path, matching: ClaudeHead.prompt),
                modifiedAt: modified)
        }
    }

    // MARK: Codex

    func codex(projectPath: String) -> [ConversationSummary] {
        var found: [ConversationSummary] = []
        var opened = 0
        for path in rolloutPaths() {
            guard found.count < Self.maxItems, opened < Self.maxRolloutsOpened else { break }
            opened += 1
            guard let head = BoundedFile.head(path, limit: Self.headBytes),
                  let meta = CodexHead.meta(head), meta.cwd == projectPath,
                  let modified = Self.modified(path)
            else { continue }
            let prompt = CodexHead.prompt(head).map { TextSanitizer.plain($0, maxLength: Self.maxPromptCharacters) }
            found.append(ConversationSummary(id: meta.id, agent: .codex, firstPrompt: prompt, modifiedAt: modified))
        }
        return found
    }

    /// Rollout files, newest day first and newest file first within a day.
    private func rolloutPaths() -> [String] {
        let root = home + "/.codex/sessions"
        var paths: [String] = []
        for year in Self.numbered(root) {
            for month in Self.numbered(year) {
                for day in Self.numbered(month) {
                    let names = Self.entries(of: day).filter { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }
                    paths += names.sorted(by: >).map { day + "/" + $0 }
                    if paths.count >= Self.maxRolloutsOpened { return paths }
                }
            }
        }
        return paths
    }

    /// Sub-directories named only by digits, highest first.
    private static func numbered(_ directory: String) -> [String] {
        entries(of: directory).filter { (1...4).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }
            .sorted(by: >).map { directory + "/" + $0 }
    }

    // MARK: Files

    private static func entries(of directory: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return Array(names.prefix(maxEntries))
    }

    /// The modification time of a regular file (not a symlink).
    private static func modified(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
    }

    private static func firstLine(in path: String, matching read: ([String: Any]) -> String?) -> String? {
        guard let head = BoundedFile.head(path, limit: headBytes) else { return nil }
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let text = read(object)
            else { continue }
            let plain = TextSanitizer.plain(text, maxLength: maxPromptCharacters)
            if !plain.isEmpty { return plain }
        }
        return nil
    }
}

/// The first prompt the person typed in a Claude transcript record.
enum ClaudeHead {
    static func prompt(_ record: [String: Any]) -> String? {
        guard record["type"] as? String == "user", ClaudeUserPrompt.isFromPerson(record),
              let message = record["message"] as? [String: Any],
              let text = ClaudeUserPrompt.text(of: message["content"]),
              !ClaudeUserPrompt.isInjected(text), !ClaudeUserPrompt.isInterrupt(text)
        else { return nil }
        return text
    }
}

/// The header and first prompt of a Codex rollout.
enum CodexHead {
    struct Meta: Equatable {
        let id: String
        let cwd: String
    }

    /// The first record must be `session_meta` with a UUID `id` and an absolute `cwd`.
    static func meta(_ head: Data) -> Meta? {
        guard let line = head.split(separator: UInt8(ascii: "\n")).first,
              let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              record["type"] as? String == "session_meta",
              let payload = record["payload"] as? [String: Any],
              let id = (payload["id"] as? String).flatMap(ConversationIndex.conversationId),
              let cwd = payload["cwd"] as? String, cwd.hasPrefix("/"), cwd.utf8.count <= 4_096
        else { return nil }
        return Meta(id: id, cwd: cwd)
    }

    /// The first `event_msg/user_message`, or `item_completed` `UserMessage`, text.
    static func prompt(_ head: Data) -> String? {
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  record["type"] as? String == "event_msg",
                  let payload = record["payload"] as? [String: Any]
            else { continue }
            if payload["type"] as? String == "user_message", let text = payload["message"] as? String {
                return text
            }
            if payload["type"] as? String == "item_completed", let item = payload["item"] as? [String: Any],
               item["type"] as? String == "UserMessage", let text = userText(item) {
                return text
            }
        }
        return nil
    }

    private static func userText(_ item: [String: Any]) -> String? {
        let parts = (item["content"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["text"] as? String }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

extension BoundedFile {
    /// Up to `limit` bytes from the start of a regular file, never through a symlink.
    static func head(_ path: String, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return handle.readData(ofLength: limit)
    }
}
