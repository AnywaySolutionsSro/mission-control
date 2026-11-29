import Foundation
import MCProtocol

/// Project sources (W4-ROOTS) in the config file: `projectRoots` keeps every source's
/// path in order, and `projectSourceDetails` the kind and depth of those that differ from
/// a folder one level deep. Since P1 the `.project` sources are the explicit projects, the
/// only projects there are; folders only suggest.
extension HostConfig {
    /// Every configured source, in the order the user added them.
    public var projectSources: [ProjectSource] {
        projectRoots.map { root in
            projectSourceDetails?.first { $0.path == root } ?? ProjectSource(path: root)
        }
    }

    /// Replaces the sources, keeping only the details that differ from the default. The
    /// sources are then in the explicit-projects format (P1).
    public mutating func setProjectSources(_ sources: [ProjectSource]) {
        explicitProjects = true
        projectRoots = sources.map(\.path)
        let special = sources.filter { $0.kind != .folder || $0.depth != ProjectSourceLimits.depths.lowerBound }
        projectSourceDetails = special.isEmpty ? nil : special
    }

    /// Each source with its path expanded (`~` is `home`).
    public func projectSourceURLs(home: String) -> [(source: ProjectSource, url: URL)] {
        projectSources.map { ($0, URL(fileURLWithPath: Self.expand($0.path, home: home))) }
    }

    /// At most `ProjectSourceLimits.maxSources` folders and `maxProjects` explicit projects,
    /// each an absolute or `~` path of bounded length without control characters, and
    /// details only for listed roots.
    func validateSources() throws {
        let projects = projectSources.filter { $0.kind == .project }.count
        guard projectRoots.count - projects <= ProjectSourceLimits.maxSources else {
            throw HostConfigError.invalidSource("more than \(ProjectSourceLimits.maxSources) project sources")
        }
        guard projects <= ProjectSourceLimits.maxProjects else {
            throw HostConfigError.invalidSource("more than \(ProjectSourceLimits.maxProjects) projects")
        }
        for root in projectRoots where !Self.isStorablePath(root) {
            throw HostConfigError.notAbsolute(root)
        }
        for detail in projectSourceDetails ?? [] where !projectRoots.contains(detail.path) {
            throw HostConfigError.invalidSource(detail.path)
        }
    }

    /// An absolute or `~` path, at most `maxPathBytes`, with no control characters.
    public static func isStorablePath(_ path: String) -> Bool {
        (path.hasPrefix("/") || path == "~" || path.hasPrefix("~/"))
            && path.utf8.count <= ProjectSourceLimits.maxPathBytes
            && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
