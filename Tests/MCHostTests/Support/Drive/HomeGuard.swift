import Darwin
import Foundation
import Testing
@testable import MCHost

/// Fails a test whose spawn could reach the real `~/.claude`, `~/.codex` or Octopod's app
/// data. Every scripted spawn passes through it (`ScriptedRuntime`).
///
/// A value is checked whole and split at `:` (path lists) and `=` (`--flag=path`, `KEY=path`);
/// each part is tilde-expanded, standardized (so `..` cannot hide a path) and compared without
/// case, as APFS does. Symlinks are resolved too, which reads the disk but never writes it.
enum HomeGuard {
    static let protectedFolders = ["/.claude", "/.codex", "/Library/Application Support/Octopod"]

    /// The account's home as Foundation and as the password database see it. `$HOME` is not
    /// trusted: a test may have pointed it at a temporary folder.
    static var realHomes: [String] {
        var homes = [NSHomeDirectory()]
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            homes.append(String(cString: directory))
        }
        return Array(Set(homes)).sorted()
    }

    static func assertIsolated(_ spec: TransportSpec, file: StaticString = #filePath, line: UInt = #line) {
        report(violations(spec, homes: realHomes), file: file, line: line)
    }

    static func assertIsolated(_ launch: AgentLaunchSpec, file: StaticString = #filePath, line: UInt = #line) {
        report(violations(launch, homes: realHomes), file: file, line: line)
    }

    /// One entry per place that reaches a protected folder of one of `homes`.
    static func violations(_ spec: TransportSpec, homes: [String]) -> [String] {
        var found: [String] = []
        if reaches(spec.executable.path, homes) { found.append("executable \(spec.executable.path)") }
        if reaches(spec.workingDirectory.path, homes) { found.append("working directory \(spec.workingDirectory.path)") }
        found += spec.arguments.filter { reaches($0, homes) }.map { "argument \($0)" }
        found += spec.environment.sorted { $0.key < $1.key }.filter { reaches($0.value, homes) }
            .map { "environment \($0.key)=\($0.value)" }
        return found
    }

    static func violations(_ launch: AgentLaunchSpec, homes: [String]) -> [String] {
        let spec = TransportSpec(
            executable: launch.executable, arguments: [], environment: launch.environment,
            workingDirectory: launch.workingDirectory)
        return violations(spec, homes: homes)
            + launch.extraDirectories.filter { reaches($0, homes) }.map { "extra directory \($0)" }
    }

    // MARK: Private

    private static func report(_ violations: [String], file: StaticString, line: UInt) {
        guard !violations.isEmpty else { return }
        let path = String(describing: file)
        let location = SourceLocation(
            fileID: "MCHostTests/" + (path as NSString).lastPathComponent, filePath: path, line: Int(line), column: 1)
        Issue.record(
            Comment(rawValue: "spawn reaches the real home: " + violations.joined(separator: "; ")), sourceLocation: location)
    }

    private static func protectedRoots(_ homes: [String]) -> [String] {
        homes.flatMap { home in protectedFolders.map { normalized(home + $0) } }
    }

    private static func reaches(_ value: String, _ homes: [String]) -> Bool {
        let roots = protectedRoots(homes)
        let parts = [value] + value.split(whereSeparator: { $0 == ":" || $0 == "=" }).map(String.init)
        let candidates = parts.flatMap { part in homes.flatMap { expansions(part, home: $0) } }
        return candidates.contains { candidate in roots.contains { candidate == $0 || candidate.hasPrefix($0 + "/") } }
    }

    /// An absolute path, or `~` / `~/x` read as each real home (never `$HOME`), as written
    /// and with symlinks resolved.
    private static func expansions(_ part: String, home: String) -> [String] {
        let path: String
        if part == "~" || part.hasPrefix("~/") {
            path = home + part.dropFirst()
        } else if part.hasPrefix("/") {
            path = part
        } else {
            return []
        }
        return [normalized(path), normalized(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)]
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
    }
}
