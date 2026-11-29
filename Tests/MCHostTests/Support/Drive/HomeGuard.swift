import Darwin
import Foundation
import Testing
@testable import MCHost

/// Fails a test whose spawn could reach the real `~/.claude`, `~/.codex` or Octopod's app
/// data (spec §7.4). Every scripted spawn passes through it (`ScriptedRuntime`).
///
/// - Every value (executable, working directory, argument, environment value, extra
///   directory) is searched for the protected roots anywhere inside it, so a root inside
///   inline JSON or a `--flag=path` is found. `~/.codex` is searched for as written, too.
/// - A relative value is also read against the working directory, and `..` is folded.
/// - `HOME`, `CLAUDE_CONFIG_DIR`, `CODEX_HOME` and `XDG_CONFIG_HOME` may not equal or lie
///   under the real home at all, and the working directory may not be the real home.
/// - Paths are folded in string code (no URL, no file system). Symlinks are followed with
///   `readlink`, one component at a time, and never inside the real home, so the guard
///   never reads (or even `lstat`s) anything there. Comparison ignores case, as APFS does.
/// - JSON-escaped slashes (`\/`) are unescaped for the search.
enum HomeGuard {
    static let protectedFolders = ["/.claude", "/.codex", "/Library/Application Support/Octopod"]
    /// Variables an agent reads its whole configuration from.
    static let homeVariables = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "HOME", "XDG_CONFIG_HOME"]

    /// The account's home as Foundation and as the password database see it. `$HOME` is not
    /// trusted: a test may have pointed it at a temporary folder.
    static var realHomes: [String] {
        var homes = [NSHomeDirectory()]
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            homes.append(String(cString: directory))
        }
        return Array(Set(homes)).sorted()
    }

    static func assertIsolated(
        _ spec: TransportSpec, file: StaticString = #filePath, line: UInt = #line, fileID: StaticString = #fileID
    ) {
        report(violations(spec, homes: realHomes), location(file, line, fileID))
    }

    static func assertIsolated(
        _ launch: AgentLaunchSpec, file: StaticString = #filePath, line: UInt = #line, fileID: StaticString = #fileID
    ) {
        report(violations(launch, homes: realHomes), location(file, line, fileID))
    }

    /// One entry per place that reaches a protected folder, or a home variable or working
    /// directory that is the real home, of one of `homes`.
    static func violations(_ spec: TransportSpec, homes: [String]) -> [String] {
        let scan = HomeScan(homes: homes, workingDirectory: spec.workingDirectory.path)
        var found: [String] = []
        if scan.reaches(spec.executable.path) { found.append("executable \(spec.executable.path)") }
        let cwd = spec.workingDirectory.path
        if scan.reaches(cwd) || scan.isHome(cwd) { found.append("working directory \(cwd)") }
        found += spec.arguments.filter(scan.reaches).map { "argument \($0)" }
        for (key, value) in spec.environment.sorted(by: { $0.key < $1.key }) {
            let homeVariable = homeVariables.contains(key) && scan.isUnderHome(value)
            if homeVariable || scan.reaches(value) { found.append("environment \(key)=\(value)") }
        }
        return found
    }

    static func violations(_ launch: AgentLaunchSpec, homes: [String]) -> [String] {
        let spec = TransportSpec(
            executable: launch.executable, arguments: [], environment: launch.environment,
            workingDirectory: launch.workingDirectory)
        let scan = HomeScan(homes: homes, workingDirectory: launch.workingDirectory.path)
        return violations(spec, homes: homes) + launch.extraDirectories.filter(scan.reaches).map { "extra directory \($0)" }
    }

    // MARK: Private

    private static func location(_ file: StaticString, _ line: UInt, _ fileID: StaticString) -> SourceLocation {
        SourceLocation(fileID: String(describing: fileID), filePath: String(describing: file), line: Int(line), column: 1)
    }

    private static func report(_ violations: [String], _ location: SourceLocation) {
        guard !violations.isEmpty else { return }
        Issue.record(
            Comment(rawValue: "spawn reaches the real home: " + violations.joined(separator: "; ")), sourceLocation: location)
    }
}

/// The checks for one spec: its homes and working directory.
struct HomeScan {
    let homes: [String]
    let workingDirectory: String
    /// The protected folders, absolute and as `~/…`, lowercased.
    let roots: [String]

    init(homes: [String], workingDirectory: String) {
        self.homes = homes.map(Self.normalized)
        self.workingDirectory = workingDirectory
        roots = homes.flatMap { home in HomeGuard.protectedFolders.map { Self.normalized(home + $0) } }
            + HomeGuard.protectedFolders.map { ("~" + $0).lowercased() }
    }

    /// The value names a protected folder: inside the text, or once read as a path.
    /// JSON may escape slashes (`\/`), so the text is searched as written and unescaped.
    func reaches(_ value: String) -> Bool {
        let text = value.lowercased()
        return contains(text) || contains(text.replacingOccurrences(of: "\\/", with: "/"))
            || paths(value).contains { path in roots.contains { Self.isAt(path, $0) } }
    }

    func isHome(_ path: String) -> Bool {
        homes.contains(Self.normalized(path))
    }

    /// For a home variable every part is a path: a plain word such as `config` is a folder
    /// relative to the working directory.
    func isUnderHome(_ value: String) -> Bool {
        paths(value, plainWordsArePaths: true).contains { path in homes.contains { Self.isAt(path, $0) } }
    }

    /// A root followed by the end or a character that cannot continue a folder name.
    private func contains(_ text: String) -> Bool {
        roots.contains { root in
            var rest = Substring(text)
            while let range = rest.range(of: root) {
                guard let next = rest[range.upperBound...].first else { return true }
                if !(next.isLetter || next.isNumber || "._-".contains(next)) { return true }
                rest = rest[range.upperBound...]
            }
            return false
        }
    }

    /// The value and its `:` / `=` parts read as paths: `~` is each real home, a relative path
    /// part is read against the working directory, and a path outside the homes is also
    /// read with its symlinks resolved.
    private func paths(_ value: String, plainWordsArePaths: Bool = false) -> [String] {
        let parts = [value] + value.split(whereSeparator: { $0 == ":" || $0 == "=" }).map(String.init)
        return parts.flatMap { part -> [String] in
            let absolute: [String]
            if part == "~" || part.hasPrefix("~/") {
                absolute = homes.map { $0 + part.dropFirst() }
            } else if part.hasPrefix("/") {
                absolute = [part]
            } else if plainWordsArePaths || part.hasPrefix(".") || part.contains("/") {
                absolute = [workingDirectory + "/" + part]
            } else {
                // A plain word (`--plain`, `en_US.UTF-8`) is no path; the text search covers it.
                absolute = []
            }
            return absolute.flatMap(expanded)
        }
    }

    private func expanded(_ path: String) -> [String] {
        let plain = Self.normalized(path)
        guard !insideHome(plain) else { return [plain] }
        return [plain, resolved(Self.folded(path))]
    }

    private func insideHome(_ path: String) -> Bool {
        let path = Self.normalized(path)
        return homes.contains { Self.isAt(path, $0) }
    }

    /// The path with its symlinks followed, one component at a time, with `readlink` only:
    /// resolution stops, unread, as soon as the path so far lies inside a home, so nothing
    /// inside the real home is ever looked at.
    private func resolved(_ path: String) -> String {
        var pending = path.split(separator: "/").map(String.init)
        var current = ""
        var hops = 0
        while !pending.isEmpty {
            let candidate = current + "/" + pending.removeFirst()
            if insideHome(candidate) { return Self.normalized(([candidate] + pending).joined(separator: "/")) }
            guard hops < 40, let target = Self.link(candidate) else {
                current = candidate
                continue
            }
            hops += 1
            let rest = target.hasPrefix("/") ? target : current + "/" + target
            pending = Self.folded(rest).split(separator: "/").map(String.init) + pending
            current = ""
        }
        return Self.normalized(current.isEmpty ? "/" : current)
    }

    /// The target of a symlink, or nil for anything else (or nothing at all).
    private static func link(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(path, &buffer, Int(PATH_MAX))
        guard count > 0 else { return nil }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func isAt(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    /// The data volume's firmlink root: `/System/Volumes/Data/Users/x` is `/Users/x`.
    static let dataVolume = ["system", "volumes", "data"]

    /// `.`, `..` and repeated slashes folded, and a leading `/System/Volumes/Data` (any case)
    /// dropped, in string code only: no URL, no file system. Every compare and every
    /// `readlink` sees this spelling, so the firmlinked one cannot slip past the home check.
    static func folded(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        if parts.count >= dataVolume.count, parts.prefix(dataVolume.count).map({ $0.lowercased() }) == dataVolume {
            parts.removeFirst(dataVolume.count)
        }
        return "/" + parts.joined(separator: "/")
    }

    static func normalized(_ path: String) -> String {
        folded(path).lowercased()
    }
}
