import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

private final class PathLog: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var value: [String] { lock.withLock { paths } }
    func append(_ path: String) { lock.withLock { paths.append(path) } }
}

/// PRJ1 review: a `.git` that is not git's own is never taken for a plain folder, the
/// worktree-container check runs only where its answer matters, and a folder of worktrees
/// diluted by build folders is still one.
@Suite struct ProjectScannerFailClosedTests {
    private func scanner(
        _ url: URL, depth: Int, kind: ProjectSourceKind = .folder,
        container: @escaping @Sendable (String) -> Bool = ProjectScanner.isWorktreeContainer
    ) -> ProjectScanner {
        ProjectScanner(
            sources: [(ProjectSource(path: url.path, kind: kind, depth: depth), url)],
            attributes: ProjectScanner.readAttributes, worktreeContainer: container)
    }

    /// One folder per kind of `.git` that exists but is no marker; each holds a repository.
    private func badMarkers(in tree: SourceTree) throws -> [String] {
        let elsewhere = try tree.folder("elsewhere/.git")
        try tree.folder("src/link-git")
        try tree.link("src/link-git/.git", to: elsewhere.path)
        try tree.folder("src/fifo-git")
        #expect(mkfifo(tree.path + "/src/fifo-git/.git", 0o600) == 0)
        try tree.folder("src/locked-git")
        try tree.text("src/locked-git/.git", "gitdir: ../elsewhere/.git")
        #expect(chmod(tree.path + "/src/locked-git/.git", 0) == 0)
        try tree.folder("src/huge-git")
        try tree.text("src/huge-git/.git", "gitdir: " + String(repeating: "x", count: ProjectMarker.maxGitFileBytes))
        try tree.folder("src/bad-git")
        try tree.text("src/bad-git/.git", "not git at all")
        try tree.folder("src/empty-gitdir")
        try tree.text("src/empty-gitdir/.git", "gitdir:   ")
        let names = ["bad-git", "empty-gitdir", "fifo-git", "huge-git", "link-git", "locked-git"]
        for name in names {
            try tree.folder("src/\(name)/inner", git: true)
        }
        return names
    }

    @Test func aFolderWithAGitThatIsNotGitsOwnIsNeverSuggestedNorLookedInside() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let names = try badMarkers(in: tree)
        try tree.folder("src/plain")
        for name in names {
            #expect(ProjectMarker.of(tree.path + "/src/" + name) == .unmarked, "\(name)")
            #expect(ProjectMarker.hasDotGit(tree.path + "/src/" + name), "\(name)")
        }
        #expect(!ProjectMarker.hasDotGit(tree.path + "/src/plain"))
        for depth in ProjectSourceLimits.depths {
            let found = scanner(tree.root.appendingPathComponent("src"), depth: depth).report().suggestions
            #expect(found.map(\.name) == ["plain"], "depth \(depth)")
        }
    }

    @Test func hasGitComesFromTheMarkerNotFromAnyDotGit() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        _ = try badMarkers(in: tree)
        let linked = tree.root.appendingPathComponent("src/link-git")
        let repo = try tree.folder("src/repo", git: true)
        let projects = ProjectScanner(
            sources: [(ProjectSource(path: linked.path, kind: .project), linked),
                      (ProjectSource(path: repo.path, kind: .project), repo)]
        ).report().projects
        #expect(projects == [
            ProjectInfo(name: "link-git", path: linked.path, hasGit: false), ProjectInfo(name: "repo", path: repo.path),
        ])
    }

    @Test func theContainerCheckRunsOnlyWhereItsAnswerMatters() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("src/group/repo", git: true)
        try tree.folder("src/group/plain-a")
        try tree.folder("src/group/plain-b")
        try tree.folder("src/top", git: true)
        let checked = PathLog()
        let found = scanner(tree.root.appendingPathComponent("src"), depth: 2) { path in
            checked.append(path)
            return ProjectScanner.isWorktreeContainer(path)
        }.report().suggestions
        #expect(found.map(\.name) == ["repo", "top"])
        // The source's children, and the repository inside `group`: never a last-level plain folder.
        #expect(checked.value.map { ($0 as NSString).lastPathComponent }.sorted() == ["group", "repo", "top"])
    }

    @Test func aFolderOfWorktreesAndBuildFoldersIsStillAContainer() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.worktree("src/checkouts/one", of: tree.path + "/src/app")
        try tree.folder("src/checkouts/node_modules")
        try tree.folder("src/checkouts/build")
        try tree.folder("src/app", git: true)
        #expect(!ProjectMarker.isWorktreeContainer(tree.path + "/src/checkouts"))
        #expect(ProjectScanner.isWorktreeContainer(tree.path + "/src/checkouts"))
        for depth in ProjectSourceLimits.depths {
            let found = scanner(tree.root.appendingPathComponent("src"), depth: depth).report().suggestions
            #expect(found.map(\.name) == ["app"], "depth \(depth)")
        }
    }
}
