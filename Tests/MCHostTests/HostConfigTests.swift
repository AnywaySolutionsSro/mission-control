import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func makeTempRoot() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("mc-cfg-" + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func mode(_ path: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

// MARK: - HostPaths

@Suite struct HostPathsTests {
    @Test func layoutUsesTheFixedNames() {
        let paths = HostPaths(root: URL(fileURLWithPath: "/tmp/mc-root"))
        #expect(paths.controlSocket.path == "/tmp/mc-root/control.sock")
        #expect(paths.hookSocket.path == "/tmp/mc-root/hook.sock")
        #expect(paths.database.path == "/tmp/mc-root/mission-control.sqlite")
        #expect(paths.settingsDir.path == "/tmp/mc-root/settings")
        #expect(paths.config.path == "/tmp/mc-root/config.json")
    }

    @Test func standardIsApplicationSupportMissionControl() {
        let root = HostPaths.standard().root.path
        #expect(root.hasSuffix("/Library/Application Support/MissionControl"))
    }

    @Test func prepareCreatesPrivateDirectories() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = HostPaths(root: base.appendingPathComponent("root"))
        try paths.prepare()
        #expect(try mode(paths.root.path) == 0o700)
        #expect(try mode(paths.settingsDir.path) == 0o700)
        // Idempotent on directories that are already ours and private.
        try paths.prepare()
    }

    @Test func prepareRefusesAnOpenDirectory() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = HostPaths(root: base)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
        #expect(throws: HostPathsError.insecureDirectory(base.path)) { try paths.prepare() }
    }

    @Test func prepareRefusesASymlinkOrFile() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: HostPathsError.insecureDirectory(link.path)) { try HostPaths(root: link).prepare() }

        let file = base.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(throws: HostPathsError.insecureDirectory(file.path)) { try HostPaths(root: file).prepare() }
    }

    @Test func prepareReportsAnUncreatableDirectory() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("file")
        try Data().write(to: file)
        let root = file.appendingPathComponent("inside")
        #expect(throws: HostPathsError.insecureDirectory(root.path)) { try HostPaths(root: root).prepare() }
    }

    @Test func writeSettingsCreatesAPrivateFileOnce() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = HostPaths(root: base.appendingPathComponent("root"))
        try paths.prepare()
        let url = try paths.writeSettings(Data("{}".utf8), sessionId: "abc")
        #expect(url == paths.settingsDir.appendingPathComponent("abc.json"))
        #expect(try Data(contentsOf: url) == Data("{}".utf8))
        #expect(try mode(url.path) == 0o600)
        // Never follows or overwrites an existing file.
        #expect(throws: HostPathsError.self) { try paths.writeSettings(Data("{}".utf8), sessionId: "abc") }
    }

    @Test func writeSettingsRefusesUnsafeIds() throws {
        let paths = HostPaths(root: URL(fileURLWithPath: "/tmp/never-used"))
        for id in ["", "../x", "a/b", ".hidden", String(repeating: "a", count: 200)] {
            #expect(throws: HostPathsError.invalidSessionId) { try paths.writeSettings(Data(), sessionId: id) }
        }
    }

    @Test func removeSettingsIgnoresMissingFiles() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = HostPaths(root: base.appendingPathComponent("root"))
        try paths.prepare()
        let url = try paths.writeSettings(Data("{}".utf8), sessionId: "gone")
        paths.removeSettings(sessionId: "gone")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        paths.removeSettings(sessionId: "gone")
        paths.removeSettings(sessionId: "../escape")
    }

    @Test func writeAllReportsAStalledWrite() throws {
        #expect(throws: HostPathsError.writeFailed("/dev/null")) {
            try HostPaths.writeAll(Data("abc".utf8), fd: -1, path: "/dev/null") { _, _, _ in 0 }
        }
        var chunks: [Int] = []
        try HostPaths.writeAll(Data("abcd".utf8), fd: -1, path: "/x") { _, _, count in
            chunks.append(count)
            return min(count, 3)
        }
        #expect(chunks == [4, 1])
    }
}

// MARK: - HostConfig

@Suite struct HostConfigTests {
    private let home = "/Users/tester"

    @Test func defaultsResolveTheFirstExistingExecutables() throws {
        let present: Set<String> = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "/usr/bin/tmux"]
        let config = try HostConfig.makeDefault(home: home) { present.contains($0) }
        #expect(config.projectRoots == ["~/code"])
        #expect(config.claudePath == "/opt/homebrew/bin/claude")
        #expect(config.tmuxPath == "/usr/bin/tmux")
        #expect(config.ntfy.enabled == false)
        #expect(config.ntfy.isValid)
    }

    @Test func homeLocalClaudeComesFirst() throws {
        let config = try HostConfig.makeDefault(home: home) { _ in true }
        #expect(config.claudePath == "/Users/tester/.local/bin/claude")
        #expect(config.tmuxPath == "/opt/homebrew/bin/tmux")
    }

    @Test func missingExecutablesAreErrors() {
        #expect(throws: HostConfigError.executableNotFound("claude")) {
            try HostConfig.makeDefault(home: home) { $0.hasSuffix("tmux") }
        }
        #expect(throws: HostConfigError.executableNotFound("tmux")) {
            try HostConfig.makeDefault(home: home) { $0.hasSuffix("claude") }
        }
    }

    @Test func validationRefusesRelativePaths() {
        let ntfy = NtfyConfig(topic: "mc-x", enabled: false)
        let cases: [(HostConfig, String)] = [
            (HostConfig(projectRoots: ["~/code"], ntfy: ntfy, claudePath: "claude", tmuxPath: "/t"), "claude"),
            (HostConfig(projectRoots: ["~/code"], ntfy: ntfy, claudePath: "/c", tmuxPath: "bin/tmux"), "bin/tmux"),
            (HostConfig(projectRoots: ["code"], ntfy: ntfy, claudePath: "/c", tmuxPath: "/t"), "code"),
            (HostConfig(projectRoots: ["~other/code"], ntfy: ntfy, claudePath: "/c", tmuxPath: "/t"), "~other/code"),
        ]
        for (config, path) in cases {
            #expect(throws: HostConfigError.notAbsolute(path)) { try config.validate() }
        }
    }

    @Test func projectRootsExpandTheHomeDirectory() {
        let config = HostConfig(
            projectRoots: ["~", "~/code", "/srv/work"], ntfy: NtfyConfig(topic: "t"),
            claudePath: "/c", tmuxPath: "/t")
        #expect(config.projectRootURLs(home: home).map(\.path) == ["/Users/tester", "/Users/tester/code", "/srv/work"])
    }

    @Test func saveAndLoadRoundTripWithMode0600() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        let config = try HostConfig.makeDefault(home: home) { _ in true }
        try config.save(to: url)
        #expect(try mode(url.path) == 0o600)
        #expect(try HostConfig.load(from: url) == config)
        // Saving again replaces the file and keeps it private.
        try config.save(to: url)
        #expect(try mode(url.path) == 0o600)
    }

    @Test func loadTightensAnOpenMode() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        let config = try HostConfig.makeDefault(home: home) { _ in true }
        try config.save(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        _ = try HostConfig.load(from: url)
        #expect(try mode(url.path) == 0o600)
    }

    @Test func loadRefusesBadFiles() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let missing = base.appendingPathComponent("missing.json")
        #expect(throws: HostConfigError.self) { try HostConfig.load(from: missing) }

        let garbage = base.appendingPathComponent("garbage.json")
        try Data("not json".utf8).write(to: garbage)
        #expect(throws: HostConfigError.invalidFile(garbage.path)) { try HostConfig.load(from: garbage) }

        let huge = base.appendingPathComponent("huge.json")
        try Data(count: HostConfig.maxFileBytes + 1).write(to: huge)
        #expect(throws: HostConfigError.invalidFile(huge.path)) { try HostConfig.load(from: huge) }

        let relative = base.appendingPathComponent("relative.json")
        let bad = HostConfig(projectRoots: ["~/code"], ntfy: NtfyConfig(topic: "t"), claudePath: "c", tmuxPath: "/t")
        try JSONEncoder().encode(bad).write(to: relative)
        #expect(throws: HostConfigError.notAbsolute("c")) { try HostConfig.load(from: relative) }

        let target = base.appendingPathComponent("target.json")
        try HostConfig.makeDefault(home: home) { _ in true }.save(to: target)
        let link = base.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: HostConfigError.self) { try HostConfig.load(from: link) }

        let directory = base.appendingPathComponent("dir.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(throws: HostConfigError.self) { try HostConfig.load(from: directory) }
    }

    @Test func loadOrCreateWritesDefaultsOnce() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        let created = try HostConfig.loadOrCreate(at: url, home: home) { _ in true }
        #expect(FileManager.default.fileExists(atPath: url.path))
        let again = try HostConfig.loadOrCreate(at: url, home: home) { _ in false }
        #expect(again == created)
    }

    @Test func saveRefusesToReplaceADirectory() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("config.json")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("inner"), withIntermediateDirectories: true)
        let config = HostConfig(projectRoots: ["~/code"], ntfy: NtfyConfig(topic: "t"), claudePath: "/c", tmuxPath: "/t")
        #expect(throws: HostConfigError.writeFailed(url.path)) { try config.save(to: url) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == ["config.json"])
    }

    /// The default lookup checks the real filesystem; the result depends on this machine.
    @Test func defaultExecutableLookupUsesTheFilesystem() throws {
        let base = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let fromDefaults = try? HostConfig.makeDefault(home: base.path)
        let created = try? HostConfig.loadOrCreate(at: base.appendingPathComponent("config.json"), home: base.path)
        #expect(fromDefaults?.claudePath == created?.claudePath)
        if let created {
            #expect(FileManager.default.isExecutableFile(atPath: created.claudePath))
            #expect(FileManager.default.isExecutableFile(atPath: created.tmuxPath))
        }
    }

    @Test func saveReportsAnUnwritableLocation() {
        let config = HostConfig(projectRoots: ["~/code"], ntfy: NtfyConfig(topic: "t"), claudePath: "/c", tmuxPath: "/t")
        let url = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/config.json")
        #expect(throws: HostConfigError.self) { try config.save(to: url) }
    }
}

// MARK: - Headline

@Suite struct HeadlineTests {
    @Test func bashShowsTheCommand() {
        let input: JSONValue = .object(["command": .string("git push origin main"), "description": .string("Push")])
        #expect(Headline.make(toolName: "Bash", input: input, project: "atelier") == "atelier · Bash: git push origin main")
    }

    @Test(arguments: [
        ("Edit", "file_path"), ("Write", "file_path"), ("MultiEdit", "file_path"), ("Read", "file_path"),
        ("NotebookEdit", "notebook_path"), ("WebFetch", "url"), ("WebSearch", "query"),
    ])
    func summaryFieldPerTool(tool: String, field: String) {
        let input: JSONValue = .object([field: .string("/x/y"), "description": .string("secret")])
        #expect(Headline.make(toolName: tool, input: input, project: "p") == "p · \(tool): /x/y")
    }

    @Test func otherToolsShowOnlyTheName() {
        let input: JSONValue = .object(["prompt": .string("do things")])
        #expect(Headline.make(toolName: "Task", input: input, project: "p") == "p · Task")
        #expect(Headline.make(toolName: "Bash", input: .object([:]), project: "p") == "p · Bash")
        #expect(Headline.make(toolName: "Bash", input: .object(["command": .number(1)]), project: "p") == "p · Bash")
    }

    @Test func hostileContentIsPlainAndCapped() {
        let command = "\u{1B}[31mrm -rf /\u{202E}\n[link](http://x)" + String(repeating: "x", count: 5_000_000)
        let headline = Headline.make(toolName: "Bash", input: .object(["command": .string(command)]), project: "p\u{7}roj")
        #expect(headline.count == Headline.maxLength)
        #expect(headline.hasPrefix("proj · Bash: rm -rf / [link](http://x)"))
        #expect(!headline.unicodeScalars.contains { $0.value < 0x20 || $0 == "\u{202E}" })
        #expect(headline.hasSuffix("…"))
    }

    @Test func detailPrefersTheCommandAndIsCapped() {
        #expect(Headline.maxDetailBytes == 16_384)
        #expect(Headline.detail(toolName: "Bash", input: .object(["command": .string("ls -la")])).text == "ls -la")
        let edit = Headline.detail(toolName: "Edit", input: .object(["file_path": .string("/a"), "old_string": .string("x")]))
        #expect(edit.text == "Path: /a\nold_string:\nx")
        let big = Headline.detail(toolName: "Bash", input: .object(["command": .string(String(repeating: "y", count: 100_000))]))
        #expect(big.text.utf8.count == Headline.maxDetailBytes)
        #expect(big.text.hasSuffix("…"))
        #expect(big.truncated)
        let exact = String(repeating: "y", count: Headline.maxDetailBytes)
        #expect(Headline.detail(toolName: "Bash", input: .object(["command": .string(exact)])) == .init(text: exact, truncated: false))
        #expect(Headline.detail(toolName: "X", input: .number(.nan)).text == "")
    }

    /// I2: cuts fall on scalar boundaries, so stacked combining marks stay valid text.
    @Test func zalgoDetailIsCutOnAScalarBoundary() {
        let zalgo = "Z" + String(repeating: "\u{0301}\u{0336}\u{20D2}", count: 5000)
        let detail = Headline.detail(toolName: "Bash", input: .object(["command": .string(zalgo)])).text
        #expect(detail.utf8.count <= Headline.maxDetailBytes)
        #expect(detail.hasSuffix("…"))
        #expect(zalgo.unicodeScalars.starts(with: detail.unicodeScalars.dropLast()))
    }

    @Test func truncateKeepsShortTextAndCutsLongText() {
        #expect(Headline.truncate("abc", maxBytes: 3) == "abc")
        #expect(Headline.truncate("abcd", maxBytes: 3) == "…")
        #expect(Headline.truncate("abcdef", maxBytes: 5) == "ab…")
        #expect(Headline.truncate("é" + "abc", maxBytes: 4) == "…")
        #expect(Headline.truncate("é" + "abcd", maxBytes: 5) == "é…")
    }

    /// M6: the push names project and tool only.
    @Test func notificationNamesProjectAndToolOnly() {
        #expect(Headline.notification(toolName: "Bash", project: "atelier") == "atelier · Bash needs you")
        let hostile = Headline.notification(toolName: "Ba\u{1B}[31msh\n", project: String(repeating: "p", count: 300))
        #expect(hostile.count == Headline.maxLength)
        #expect(!hostile.unicodeScalars.contains { $0.value < 0x20 })
    }
}
