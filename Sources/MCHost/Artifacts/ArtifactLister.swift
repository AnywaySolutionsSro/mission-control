import Foundation
import MCCore
import MCProtocol

/// Finds a project's artifact candidates: files git sees as untracked or modified, typical
/// build outputs, and pinned paths. Every candidate is then checked by `ArtifactScope`;
/// what fails the check is never listed.
struct ArtifactLister: Sendable {
    static let git = URL(fileURLWithPath: "/usr/bin/git")
    /// Directories (relative to the project) searched for build outputs, at most `maxDepth` deep.
    static let buildDirectories = ["build", "dist", "out", "release", "artifacts", "Products"]
    /// Extensions that count as a build output in a build directory.
    static let buildExtensions: Set<String> = [
        "app", "dmg", "pkg", "zip", "ipa", "apk", "aab", "xcarchive", "pdf", "html", "tgz", "gz",
    ]
    /// Extensions that count as a build output at the project's top level.
    static let topLevelExtensions: Set<String> = ["app", "dmg", "pkg", "zip", "ipa", "apk", "xcarchive"]
    static let maxDepth = 3
    /// Directory entries visited per build directory, so a huge tree stays cheap.
    static let maxVisited = 5_000
    /// A listing stays well inside one protocol line (`LineCodec.maxLineBytes`): each item
    /// counts its paths, escaped at worst, plus room for the other fields.
    static let maxListingBytes = 768 * 1024
    static let itemOverheadBytes = 256

    let runner: any ProcessRunning
    let home: String
    let maxBytes: Int64

    /// `git ls-files` lists untracked (not ignored) and modified files relative to `-C`,
    /// NUL-separated. Run through `env` with the whole `GitHardening` (no hook, fsmonitor,
    /// signature program or lazy fetch a repository's config could start), no pager and no
    /// optional locks.
    static func gitArguments(project: String) -> [String] {
        GitHardening.arguments(git: git, [
            "-C", project, "--no-pager", "--no-optional-locks",
            "ls-files", "-z", "--others", "--modified", "--exclude-standard", "--deduplicate",
        ])
    }

    /// The listing, pinned first, then mentioned by the agent (A2: in the project or the
    /// session's `scratchpad`), then changed in git, then build outputs; newest first within
    /// each, at most `ArtifactLimits.maxListed`.
    func list(project: String, pins: [String], scratchpad: String? = nil, mentions: [String] = []) async -> [ArtifactInfo] {
        let roots = [ArtifactRoot.project: project, .scratchpad: scratchpad].compactMapValues { $0 }
        let mentioned = mentions.compactMap {
            ArtifactMentions.locate($0, project: project, scratchpad: scratchpad, home: home)
        }
        var seen: Set<String> = []
        var items: [ArtifactInfo] = []
        let groups: [(ArtifactOrigin, [(ArtifactRoot, String)])] = [
            (.pinned, pins.map { (.project, $0) }),
            (.mentioned, Array(mentioned.prefix(ArtifactMentions.maxListed))),
            (.changedInGit, await changedInGit(project).map { (.project, $0) }),
            (.buildOutput, Self.buildOutputs(project).map { (.project, $0) }),
        ]
        for (origin, paths) in groups {
            var group: [ArtifactInfo] = []
            for (root, path) in paths {
                // Every root in `paths` has a folder: mentions are only located in one.
                let folder = roots[root]!
                let id = ArtifactInfo.id(for: path, root: root)
                guard !seen.contains(id),
                      case .success(let target) = ArtifactScope(projectRoot: folder, home: home, maxBytes: maxBytes).check(path)
                else { continue }
                seen.insert(id)
                group.append(Self.info(project: folder, relativePath: path, target: target, origin: origin, root: root))
            }
            items += group.sorted { $0.modifiedAt > $1.modifiedAt }
        }
        return Self.fitting(items)
    }

    /// The leading items that fit `budget` bytes, at most `ArtifactLimits.maxListed`.
    static func fitting(_ items: [ArtifactInfo], budget start: Int = maxListingBytes) -> [ArtifactInfo] {
        var budget = start
        return Array(items.prefix { item in
            // Doubled: JSON may escape every byte of a path (quotes, backslashes).
            budget -= 2 * (item.projectPath.utf8.count + item.relativePath.utf8.count) + itemOverheadBytes
            return budget >= 0
        }.prefix(ArtifactLimits.maxListed))
    }

    static func info(
        project: String, relativePath: String, target: ArtifactScope.Target, origin: ArtifactOrigin,
        root: ArtifactRoot = .project
    ) -> ArtifactInfo {
        switch target {
        case .file(_, let size, let modified, _):
            ArtifactInfo(
                projectPath: project, relativePath: relativePath,
                kind: ArtifactKind.classify(relativePath, isDirectory: false),
                sizeBytes: size, modifiedAt: modified, isDirectory: false, origin: origin, root: root)
        case .bundle(_, let size, let modified):
            ArtifactInfo(
                projectPath: project, relativePath: relativePath,
                kind: ArtifactKind.classify(relativePath, isDirectory: true),
                sizeBytes: size, modifiedAt: modified, isDirectory: true, origin: origin, root: root)
        }
    }

    /// Empty when the project is not a git repository or git fails.
    private func changedInGit(_ project: String) async -> [String] {
        guard let result = try? await runner.run(GitHardening.env, Self.gitArguments(project: project), stdin: nil),
              result.status == 0
        else { return [] }
        return Self.parseNulSeparated(result.stdout)
    }

    /// NUL-separated UTF-8 paths (invalid UTF-8 dropped), at most twice the listing cap.
    static func parseNulSeparated(_ data: Data) -> [String] {
        data.split(separator: 0).prefix(2 * ArtifactLimits.maxListed).compactMap { String(validating: $0, as: UTF8.self) }
    }

    /// Bundles, packages and documents in the build directories (depth ≤ `maxDepth`, never
    /// inside a bundle), and bundles or packages at the project's top level.
    static func buildOutputs(_ project: String) -> [String] {
        let root = URL(fileURLWithPath: project)
        var found = topLevel(root)
        for directory in buildDirectories {
            found += walk(root.appendingPathComponent(directory), prefix: directory)
        }
        return found
    }

    private static func topLevel(_ root: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { topLevelExtensions.contains(($0 as NSString).pathExtension.lowercased()) }.sorted()
    }

    /// Hidden entries are skipped; nothing inside a match (a bundle) is visited.
    private static func walk(_ directory: URL, prefix: String) -> [String] {
        let walker = FileManager.default.enumerator(atPath: directory.path)
        var found: [String] = []
        var visited = 0
        while let entry = walker?.nextObject() as? String, visited < maxVisited {
            visited += 1
            let name = (entry as NSString).lastPathComponent
            let depth = entry.split(separator: "/").count
            if name.hasPrefix(".") || depth >= maxDepth || buildExtensions.contains((name as NSString).pathExtension.lowercased()) {
                walker?.skipDescendants()
            }
            guard !name.hasPrefix("."), buildExtensions.contains((name as NSString).pathExtension.lowercased()) else { continue }
            found.append(prefix + "/" + entry)
        }
        return found
    }
}
