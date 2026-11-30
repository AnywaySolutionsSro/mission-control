import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// PRJ1: a folder source also suggests folders that are not git repositories, when no
/// repository sits inside them within the source's depth.
@Suite struct ProjectScannerPlainFolderTests {
    private func suggestions(
        _ tree: SourceTree, _ folder: String = "", depth: Int = 1, excluded: [String] = [],
        budget: Int = ProjectScanner.maxScanned
    ) -> [ProjectInfo] {
        let url = folder.isEmpty ? tree.root : tree.root.appendingPathComponent(folder)
        return ProjectScanner(
            sources: [(ProjectSource(path: url.path, depth: depth), url)], excluded: excluded,
            attributes: ProjectScanner.readAttributes, budget: budget
        ).report().suggestions
    }

    @Test func aPlainFolderWithNoRepositoryInsideIsSuggestedWithoutGit() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("cad/followme/parts/screws")
        try tree.file("cad/followme/parts/model.step")
        try tree.folder("cad/empty")
        for depth in ProjectSourceLimits.depths {
            #expect(suggestions(tree, "cad", depth: depth) == [
                ProjectInfo(name: "empty", path: tree.path + "/cad/empty", hasGit: false),
                ProjectInfo(name: "followme", path: tree.path + "/cad/followme", hasGit: false),
            ], "depth \(depth)")
        }
    }

    @Test func aPlainFolderHoldingRepositoriesWithinTheDepthYieldsThemNotItself() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("work/client/app", git: true)
        try tree.folder("work/client/notes")
        try tree.folder("work/solo")
        #expect(suggestions(tree, "work", depth: 2) == [
            ProjectInfo(name: "app", path: tree.path + "/work/client/app"),
            ProjectInfo(name: "solo", path: tree.path + "/work/solo", hasGit: false),
        ])
    }

    @Test func aPlainFolderWhoseRepositoriesLieDeeperThanTheDepthIsSuggestedItself() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("work/client/app", git: true)
        try tree.folder("work/group/inner/deep", git: true)
        #expect(suggestions(tree, "work", depth: 1).map(\.name) == ["client", "group"])
        #expect(suggestions(tree, "work", depth: 2).map(\.name) == ["app", "group"])
    }

    @Test func hiddenBuildToolAndWorktreeFoldersAreNeverSuggested() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("code/.hidden")
        for name in ["node_modules", "build", "dist", "target", "Pods", "DerivedData", "__pycache__", "venv"] {
            try tree.folder("code/" + name)
        }
        try tree.worktree("code/feature", of: tree.path + "/code/app")
        try tree.worktree("code/checkouts/one", of: tree.path + "/code/app")
        try tree.folder("code/app", git: true)
        try tree.folder("code/plain")
        // A tool folder is not looked inside either: its packages are not projects.
        try tree.folder("code/group/node_modules/pkg", git: true)
        try tree.folder("code/group/real", git: true)
        try tree.folder("code/ignored")
        for depth in ProjectSourceLimits.depths {
            let found = suggestions(tree, "code", depth: depth, excluded: [tree.path + "/code/ignored"])
            #expect(found.map(\.name) == (depth == 1 ? ["app", "group", "plain"] : ["app", "plain", "real"]), "depth \(depth)")
        }
        #expect(ProjectScanner.toolFolders.isSuperset(of: LeftoverScanner.buildFolders))
    }

    @Test func aPlainFolderIsSuggestedOnlyWhenItWasLookedThroughWithinTheBudget() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        try tree.folder("work/a/one")
        try tree.folder("work/a/two")
        try tree.folder("work/a/three")
        // `a` and its three children: four children examined.
        #expect(suggestions(tree, "work", depth: 2, budget: 3).isEmpty)
        #expect(suggestions(tree, "work", depth: 2, budget: 4).map(\.name) == ["a"])
        // Detect's probe: unknown when the budget runs out before `a` is looked through.
        func probe(_ budget: Int) -> Bool? {
            ProjectScanner(sources: [], attributes: ProjectScanner.readAttributes, budget: budget)
                .holdsRepository(tree.root.appendingPathComponent("work/a"), levels: 1)
        }
        #expect(probe(2) == nil)
        #expect(probe(3) == false)
    }

    @Test func aPlainFolderThatCannotBeListedIsNotSuggested() throws {
        let tree = try SourceTree()
        defer { tree.cleanup() }
        let locked = try tree.folder("work/locked")
        try tree.folder("work/open")
        #expect(chmod(locked.path, 0) == 0)
        defer { _ = chmod(locked.path, 0o755) }
        #expect(suggestions(tree, "work", depth: 2).map(\.name) == ["open"])
    }
}
