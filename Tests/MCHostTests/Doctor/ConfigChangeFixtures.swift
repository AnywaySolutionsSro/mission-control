import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Requests and helpers for the config change suites, over a `DoctorHome` (a temporary home;
/// nothing here names the real one).
enum ConfigChangeFixtures {
    static func edit(_ old: String, _ new: String) -> JSONValue {
        .object(["old": .string(old), "new": .string(new)])
    }

    static func file(_ target: String, path: String? = nil, edits: [JSONValue]? = nil, content: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["target": .string(target)]
        if let path { fields["path"] = .string(path) }
        if let edits { fields["edits"] = .array(edits) }
        if let content { fields["content"] = .string(content) }
        return .object(fields)
    }

    static func request(_ files: JSONValue...) -> JSONValue {
        .object(["files": .array(files)])
    }

    /// A hooks-only change to the user's Claude settings, a new `AGENTS.md` and a new `CLAUDE.md`.
    static func threeFiles() -> JSONValue {
        request(
            file("claude-user-settings", edits: [edit("\"timeout\": 5", "\"timeout\": 10")]),
            file("agents-md", content: "# Agents\nUse the test suite.\n"),
            file("claude-md", content: "# Notes\n"))
    }

    static func read(_ url: URL) -> String? {
        FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    static func mode(_ path: String) -> mode_t {
        var info = stat()
        lstat(path, &info)
        return info.st_mode & 0o7777
    }

    static func sha(_ text: String) -> String {
        ConfigWriter.sha256(Data(text.utf8)) ?? ""
    }
}

extension DoctorHome {
    var settings: URL { home.appendingPathComponent(".claude/settings.json") }
    var agentsMd: URL { project.appendingPathComponent("AGENTS.md") }
    var claudeMd: URL { project.appendingPathComponent("CLAUDE.md") }
    var backupsRoot: URL { base.appendingPathComponent("app/config-backups") }
    var backups: ConfigBackups { ConfigBackups(root: backupsRoot) }

    func build(_ request: JSONValue) throws -> [PlannedChange] {
        try ConfigChangePolicy.build(request, roots: roots)
    }
}
