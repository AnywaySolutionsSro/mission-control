import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A temporary home folder and project holding made-up agent config (the fixtures under
/// `Fixtures/doctor`). Nothing here names or reads a real home folder. Every invented
/// credential holds the word `FAKE`, so `expectNoSecret` can check any output.
struct DoctorHome {
    let base: URL
    let home: URL
    let project: URL

    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/doctor")

    init() throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-doctor-" + UUID().uuidString.prefix(8))
        home = base.appendingPathComponent("home")
        project = home.appendingPathComponent("code/demo")
        try copy("config.toml", to: ".codex/config.toml")
        try copy("codex-hooks.json", to: ".codex/hooks.json")
        try copy("claude-settings.json", to: ".claude/settings.json")
        try copy("claude.json", to: ".claude.json")
        try copy("project-settings.json", to: "code/demo/.claude/settings.json")
        try copy("mcp.json", to: "code/demo/.mcp.json")
        // What must never be opened.
        try write(".codex/auth.json", #"{"tokens": {"access_token": "FAKEAUTHJSON"}}"#)
        try write(".claude/.credentials.json", #"{"claudeAiOauth": {"accessToken": "FAKECREDENTIALS"}}"#)
        try write(".codex/hooks/token.js", "// FAKETOKENJS\n")
        try write(".ssh/id_rsa", "FAKESSHKEY\n")
        // Hook scripts.
        try write(".codex/hooks/a.js", "const input = require('fs').readFileSync(0, 'utf8')\nconsole.log(input)\n")
        try write(".codex/hooks/adapter.js", "#!/usr/bin/env node\nexport API_TOKEN=FAKESCRIPTTOKEN\nprocess.stdout.write('{}')\n", mode: 0o755)
        try write(".claude/plugins/cache/ecc/hooks/run.js", "// the plugin's hook runner\nconst key = 'sk-ant-FAKERUNNER0123456789'\n")
        try write(".claude/plugins/cache/ecc/other.js", "// FAKEOTHERJS not a hook\n")
        try write("outside.txt", "FAKEOUTSIDE a private note\n")
        try write("code/demo/.claude/hooks/check.sh", "#!/bin/sh\necho ok\n", mode: 0o755)
        try write("code/demo/README.md", "# Demo\n")
        try FileManager.default.createSymbolicLink(
            atPath: home.appendingPathComponent(".codex/hooks/link-to-ssh").path,
            withDestinationPath: home.appendingPathComponent(".ssh/id_rsa").path)
    }

    /// The roots as the tools build them.
    var roots: AgentConfigRoots { AgentConfigRoots(home: home.path, project: project.path) }
    var userRoots: AgentConfigRoots { AgentConfigRoots(home: home.path, project: nil) }

    /// A doctor run's context over this home, with or without the project.
    func context(project attached: Bool = true) -> ToolContext {
        var context = ToolContext(kind: .doctor, files: attached ? ProjectFiles(root: project)?.hidingAgentConfig : nil, allowsPanelProposals: true)
        context.projectPath = attached ? project.path : ""
        context.home = home.path
        return context
    }

    func call(_ name: String, _ input: [String: JSONValue] = [:], project: Bool = true) async -> ToolOutcome {
        let context = context(project: project)
        var allowance = RunAllowance(kind: .doctor)
        return await SupervisorTools.registry.call(name, input: .object(input), context: context, allowance: &allowance)
    }

    /// The text of a call that must answer.
    func text(_ name: String, _ input: [String: JSONValue] = [:], project: Bool = true) async -> String {
        guard case .text(let text) = await call(name, input, project: project) else {
            Issue.record("\(name) should answer")
            return ""
        }
        return text
    }

    func write(_ path: String, _ text: String, mode: Int = 0o644) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func copy(_ fixture: String, to path: String) throws {
        let text = try String(contentsOf: Self.fixtures.appendingPathComponent(fixture), encoding: .utf8)
        try write(path, text.replacingOccurrences(of: "__PROJECT__", with: project.path))
    }

    /// Every file under the base with its bytes, mode and modification time: two snapshots
    /// are equal only when nothing was written, added, removed or touched.
    func snapshot() -> [String: String] {
        var files: [String: String] = [:]
        let walker = FileManager.default.enumerator(atPath: base.path)
        while let name = walker?.nextObject() as? String {
            let path = base.appendingPathComponent(name).path
            var info = stat()
            lstat(path, &info)
            let bytes = FileManager.default.contents(atPath: path).map { $0.base64EncodedString() } ?? "-"
            files[name] = "\(info.st_mode) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(bytes)"
        }
        return files
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }

    static func with(_ body: (DoctorHome) async throws -> Void) async throws {
        let home = try DoctorHome()
        defer { home.cleanup() }
        try await body(home)
    }

    static func with(_ body: (DoctorHome) throws -> Void) throws {
        let home = try DoctorHome()
        defer { home.cleanup() }
        try body(home)
    }
}

/// No invented credential of the fixtures is in `text`.
func expectNoSecret(_ text: String, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(!text.contains("FAKE"), comment, sourceLocation: sourceLocation)
}

func fixtureText(_ name: String) throws -> String {
    try String(contentsOf: DoctorHome.fixtures.appendingPathComponent(name), encoding: .utf8)
}

func jsonValue(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}
