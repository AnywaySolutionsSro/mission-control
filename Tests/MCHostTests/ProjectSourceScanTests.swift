import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A temporary folder, resolved (`/private/var/…`), removed by `cleanup`.
struct SourceTree {
    let root: URL

    init() throws {
        let url = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-src-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = url
    }

    var path: String { root.path }

    @discardableResult
    func folder(_ relative: String, git: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if git {
            try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true)
        }
        return url
    }

    func file(_ relative: String) throws {
        try Data("x".utf8).write(to: root.appendingPathComponent(relative))
    }

    func link(_ relative: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(relative).path, withDestinationPath: target)
    }

    func cleanup() {
        _ = chmod(root.path, 0o755)
        try? FileManager.default.removeItem(at: root)
    }
}

/// W4-ROOTS, P1: scanning sources of each kind, deduplicating across sources, and saying
/// why a source yields nothing.
@Suite struct ProjectSourceScanTests {
    private func scan(
        _ sources: [(ProjectSource, URL)], excluded: [String] = [],
        flags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags
    ) -> ProjectScanReport {
        ProjectScanner(sources: sources, excluded: excluded, attributes: ProjectScanner.readAttributes, mountFlags: flags).report()
    }

    @Test func aMixedFolderSuggestsItsRepositoriesAndPlainFolders() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("mixed/repo", git: true)
        try tree.folder("mixed/plain")
        try tree.folder("mixed/.hidden", git: true)
        try tree.file("mixed/notes.txt")
        let outside = try tree.folder("outside", git: true)
        try tree.link("mixed/link", to: outside.path)
        let source = ProjectSource(path: tree.path + "/mixed")
        let report = scan([(source, tree.root.appendingPathComponent("mixed"))])
        let found = [
            ProjectInfo(name: "plain", path: tree.path + "/mixed/plain", hasGit: false),
            ProjectInfo(name: "repo", path: tree.path + "/mixed/repo"),
        ]
        #expect(report.projects.isEmpty && report.suggestions == found)
        #expect(report.statuses == [ProjectSourceStatus(source: source, projectCount: 2, suggestions: found)])
    }

    @Test func depthTwoLooksInsideFoldersThatAreNotRepositories() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("work/top", git: true)
        try tree.folder("work/client/app", git: true)
        try tree.folder("work/client/site")
        try tree.folder("work/client/app/inner", git: true)
        // `client` holds a repository: it groups, and its plain `site` is not suggested.
        let source = ProjectSource(path: tree.path + "/work", depth: 2)
        let report = scan([(source, tree.root.appendingPathComponent("work"))])
        #expect(report.suggestions.map(\.name) == ["app", "top"])
    }

    @Test func anExplicitProjectIsAProjectGitOrNot() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let repo = try tree.folder("repo", git: true)
        let plain = try tree.folder("cad/followme")
        try tree.file("file")
        let worktree = try tree.worktree("wt")
        let report = scan([
            (ProjectSource(path: repo.path, kind: .project), repo),
            (ProjectSource(path: plain.path, kind: .project), plain),
            (ProjectSource(path: tree.path + "/file", kind: .project), tree.root.appendingPathComponent("file")),
            (ProjectSource(path: worktree.path, kind: .project), worktree),
        ])
        #expect(report.projects == [
            ProjectInfo(name: "followme", path: plain.path, hasGit: false), ProjectInfo(name: "repo", path: repo.path),
        ])
        #expect(report.statuses.map(\.problem) == [nil, nil, ProjectScanner.notFolder, ProjectScanner.worktree])
        #expect(report.statuses.map(\.projectCount) == [1, 1, 0, 0])
    }

    @Test func anExplicitProjectIsNeverSuggestedAndSharedOnesAreCounted() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let code = try tree.folder("code")
        let app = try tree.folder("code/app", git: true)
        try tree.folder("code/web", git: true)
        try tree.link("alias", to: code.path)
        try tree.link("relative", to: "code")
        let alias = tree.root.appendingPathComponent("alias")
        let relative = tree.root.appendingPathComponent("relative")
        let report = scan([
            (ProjectSource(path: code.path), code),
            (ProjectSource(path: app.path, kind: .project), app),
            (ProjectSource(path: alias.path), alias),
            (ProjectSource(path: relative.path), relative),
        ])
        #expect(report.projects.map(\.path) == [app.path])
        #expect(report.suggestions.map(\.path) == [code.path + "/web"])
        #expect(report.statuses.map(\.projectCount) == [1, 1, 0, 0])
        #expect(report.statuses.map(\.sharedCount) == [0, 0, 1, 1])
    }

    @Test func worktreesAndFoldersOfThemAreNeverSuggested() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("code/octopod", git: true)
        try tree.worktree("code/octopod-wt/P1", of: tree.path + "/code/octopod")
        try tree.worktree("code/octopod-wt/P2", of: tree.path + "/code/octopod")
        try tree.folder("code/octopod-wt/P3", git: true)
        try tree.worktree("code/feature-branch", of: tree.path + "/code/octopod")
        // A repository whose children are mostly worktrees (a bare-repository layout).
        try tree.folder("code/bare")
        try tree.text("code/bare/.git", "gitdir: ./.bare")
        try tree.worktree("code/bare/main", of: tree.path + "/code/bare")
        try tree.worktree("code/bare/fix", of: tree.path + "/code/bare")
        for depth in ProjectSourceLimits.depths {
            let source = ProjectSource(path: tree.path + "/code", depth: depth)
            let report = scan([(source, tree.root.appendingPathComponent("code"))])
            #expect(report.suggestions.map(\.name) == ["octopod"], "depth \(depth)")
        }
    }

    @Test func octopodsOwnWorktreesAreNeverSuggested() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let worktrees = try tree.folder("Octopod/worktrees")
        try tree.folder("Octopod/worktrees/0123456789abcdef", git: true)
        try tree.folder("code/app", git: true)
        try tree.link("code/linked", to: worktrees.path)
        // A source that is itself a link into them, and a project there.
        try tree.link("into", to: worktrees.path)
        let into = tree.root.appendingPathComponent("into")
        let inside = tree.root.appendingPathComponent("Octopod/worktrees/0123456789abcdef")
        let report = scan(
            [(ProjectSource(path: worktrees.path), worktrees), (ProjectSource(path: into.path), into),
             (ProjectSource(path: tree.path + "/code"), tree.root.appendingPathComponent("code")),
             (ProjectSource(path: inside.path, kind: .project), inside)],
            excluded: [worktrees.path, tree.path + "/nowhere"])
        #expect(report.suggestions.map(\.name) == ["app"])
        #expect(report.projects.isEmpty)
        #expect(report.statuses.last?.problem == ProjectScanner.worktree)
    }

    @Test func aFolderThatVanishedIsKnownByItsPath() {
        #expect(ProjectScanner.identity(of: "/nonexistent/a") == AnyHashable("/nonexistent/a"))
        #expect(ProjectScanner.resolved("/nonexistent/a") == "/nonexistent/a")
    }

    @Test func aSourceThatCannotBeScannedSaysWhy() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let locked = try tree.folder("locked")
        try tree.folder("locked/a", git: true)
        let remote = try tree.folder("remote")
        let missing = tree.root.appendingPathComponent("gone")
        #expect(chmod(locked.path, 0) == 0)
        defer { _ = chmod(locked.path, 0o755) }
        let flags: @Sendable (String) -> UInt32? = { path in path.hasSuffix("/remote") ? 0 : PathGuard.mountFlags(of: path) }
        let report = scan(
            [(ProjectSource(path: locked.path), locked), (ProjectSource(path: missing.path), missing),
             (ProjectSource(path: remote.path), remote), (ProjectSource(path: missing.path, kind: .project), missing),
             (ProjectSource(path: remote.path, kind: .project), remote)],
            flags: flags)
        #expect(report.projects.isEmpty && report.suggestions.isEmpty)
        #expect(report.statuses.map(\.problem) == [
            ProjectScanner.unreadable, ProjectScanner.missing, ProjectScanner.onNetwork, ProjectScanner.missing,
            ProjectScanner.onNetwork,
        ])
    }
}
