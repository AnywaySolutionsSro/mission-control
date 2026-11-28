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

/// W4-ROOTS: scanning sources of each kind, deduplicating across sources, and saying why a
/// source yields nothing.
@Suite struct ProjectSourceScanTests {
    private func scan(_ sources: [(ProjectSource, URL)], flags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags)
        -> ProjectScanReport {
        ProjectScanner(sources: sources, attributes: ProjectScanner.readAttributes, mountFlags: flags).report()
    }

    @Test func aMixedFolderYieldsEveryRealFolderOnce() throws {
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
        #expect(report.projects == [
            ProjectInfo(name: "plain", path: tree.path + "/mixed/plain", hasGit: false),
            ProjectInfo(name: "repo", path: tree.path + "/mixed/repo"),
        ])
        #expect(report.statuses == [ProjectSourceStatus(source: source, projectCount: 2)])
        #expect(!report.projects[0].isGitRepository && report.projects[1].isGitRepository)
    }

    @Test func depthTwoLooksInsideFoldersThatAreNotRepositories() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("work/top", git: true)
        try tree.folder("work/client/app", git: true)
        try tree.folder("work/client/site")
        try tree.folder("work/client/app/inner", git: true)
        let source = ProjectSource(path: tree.path + "/work", depth: 2)
        let report = scan([(source, tree.root.appendingPathComponent("work"))])
        #expect(report.projects.map(\.name) == ["app", "site", "top"])
    }

    @Test func aSingleProjectSourceIsOneProjectGitOrNot() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let repo = try tree.folder("repo", git: true)
        let plain = try tree.folder("cad/followme")
        try tree.file("file")
        let report = scan([
            (ProjectSource(path: repo.path, kind: .project), repo),
            (ProjectSource(path: plain.path, kind: .project), plain),
            (ProjectSource(path: tree.path + "/file", kind: .project), tree.root.appendingPathComponent("file")),
        ])
        #expect(report.projects == [
            ProjectInfo(name: "followme", path: plain.path, hasGit: false), ProjectInfo(name: "repo", path: repo.path),
        ])
        #expect(report.statuses.map(\.problem) == [nil, nil, ProjectScanner.notFolder])
    }

    @Test func projectsReachedTwiceAreListedOnceAndCountedAsShared() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let code = try tree.folder("code")
        let app = try tree.folder("code/app", git: true)
        try tree.folder("code/web")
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
        #expect(report.projects.map(\.path) == [app.path, code.path + "/web"])
        #expect(report.statuses.map(\.projectCount) == [2, 1, 2, 2])
        #expect(report.statuses.map(\.sharedCount) == [0, 1, 2, 2])
    }

    @Test func aFolderThatVanishedIsKnownByItsPath() {
        #expect(ProjectScanner.identity(of: "/nonexistent/a") == AnyHashable("/nonexistent/a"))
    }

    @Test func aSourceThatCannotBeScannedSaysWhy() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let locked = try tree.folder("locked")
        try tree.folder("locked/a")
        let remote = try tree.folder("remote")
        let missing = tree.root.appendingPathComponent("gone")
        #expect(chmod(locked.path, 0) == 0)
        defer { _ = chmod(locked.path, 0o755) }
        let report = scan(
            [(ProjectSource(path: locked.path), locked), (ProjectSource(path: missing.path), missing),
             (ProjectSource(path: remote.path), remote)],
            flags: { path in path.hasSuffix("/remote") ? 0 : PathGuard.mountFlags(of: path) })
        #expect(report.projects.isEmpty)
        #expect(report.statuses.map(\.problem) == [ProjectScanner.unreadable, ProjectScanner.missing, ProjectScanner.onNetwork])
        #expect(throws: ProjectScannerError.unreadableRoot(locked.path)) {
            try ProjectScanner(sources: [(ProjectSource(path: locked.path), locked)]).scan()
        }
    }
}
