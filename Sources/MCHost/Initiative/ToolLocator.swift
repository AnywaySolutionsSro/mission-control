import Foundation

/// Finds a package manager at one of its fixed candidate paths, as `GitTools` does, never by a
/// search a repository or a package can influence (no `PATH`, no shims in a project).
struct ToolLocator: Sendable {
    /// Each tool's candidate paths, in order: Apple silicon Homebrew, Intel Homebrew, then the
    /// Command Line Tools where there is one. Never `/usr/bin/python3`: that is a stub that opens
    /// an install dialog when the Command Line Tools are missing.
    static let candidates: [String: [String]] = [
        "brew": ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"],
        "npm": ["/opt/homebrew/bin/npm", "/usr/local/bin/npm"],
        "pnpm": ["/opt/homebrew/bin/pnpm", "/usr/local/bin/pnpm"],
        "python3": ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/Library/Developer/CommandLineTools/usr/bin/python3"],
    ]

    /// Whether a path is an executable file. Tests pass a fake; nothing is run to find out.
    var isExecutable: @Sendable (String) -> Bool

    init(isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) {
        self.isExecutable = isExecutable
    }

    /// The first executable candidate of `tool`, or nil when it is not installed (or unknown).
    func locate(_ tool: String) -> URL? {
        Self.candidates[tool, default: []].first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }
}
