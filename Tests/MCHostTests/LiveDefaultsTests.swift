import Foundation
import Testing

/// A scan of the sources, like the allow-list for git: the real system is named in one
/// place, and no test can reach it by leaving an argument out.
///
/// - `Sources/`: the app's tmux server, real process runners, the live agent runtime, the
///   system's process probe, the login shell, the Keychain, this Mac's git
///   (`GitTools.locate`) and the user's home are named
///   only in the files listed here. `Sources/Octopod/OctopodApp.swift` is the composition
///   root. So are the process's own environment and the broker's real system. The other entries are default arguments that were there before this rule: each
///   is listed by file, so a new one fails the test, and so does a stale entry.
/// - `Tests/`: nothing names the app's live environment or its live pieces (`liveOnly`: tests
///   give the shell an `AppEnvironment` of fakes), installs an event monitor without
///   naming it, sweeps forwards without a listing, calls the app's factory, launches a
///   headless host without naming its factory, builds a host or a tmux controller
///   without naming its runner and its tmux server, or locates git on the real disk
///   (`locate(lookup:` on any receiver without `isExecutable:`).
/// - Both: no code changes the process's environment (`setenv`, `unsetenv`, `putenv`).
@Suite struct LiveDefaultsTests {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let compositionRoot = "Sources/Octopod/OctopodApp.swift"

    /// Token → the files that may name it in code (comments do not count).
    static let allowed: [String: Set<String>] = [
        "TerminalCommand.tmuxServer": [compositionRoot],
        "AgentRuntime.live": [compositionRoot],
        "BrokerRuntime.live": [compositionRoot],
        // The live runtime's own name, unprefixed: only where it is defined.
        "live(log:": [compositionRoot, "Sources/MCHost/Drive/AgentRuntime+Live.swift"],
        "Probe.live": [compositionRoot],
        "LoginShellPath.live()": [compositionRoot],
        "KeychainSecretStore()": [compositionRoot],
        "GitTools.locate(": [compositionRoot],
        "locate(lookup:": [compositionRoot],
        // The real disk's check for git: only the app passes it to `locate`.
        "GitTools.isExecutableFile": [compositionRoot],
        // Learning what a git is made of runs processes: only through the host's `GitTools`.
        "GitInstalls(runner:": ["Sources/MCHost/Git/GitTools.swift"],
        "homeDirectoryForCurrentUser": [compositionRoot],
        // The doctor's hook tests run the user's own hooks: only the app passes the real runner.
        "SpawnedHookProcess(": [compositionRoot],
        // A connection to the real tmux socket: only the host's runtime.
        "socket: .system": ["Sources/MCUI/App/HostRuntime.swift"],
        "SystemProcessRunner(": [
            compositionRoot,
            // Default arguments from before this rule. Do not add to them.
            "Sources/MCAccess/AppKeyStore.swift", "Sources/MCAccess/HostKeyPinner.swift",
            "Sources/MCHost/Artifacts/ArtifactService.swift", "Sources/MCHost/Git/GitService.swift",
            "Sources/MCHost/Process/LoginShellPath.swift", "Sources/MCHost/Review/ChangeReview.swift",
            "Sources/MCHost/Supervisor/SupervisorService.swift",
        ],
        "NSHomeDirectory()": [
            compositionRoot,
            // Default arguments from before this rule. Do not add to them.
            "Sources/MCClient/Network/SSHControlDirectory.swift", "Sources/MCClient/Offline/OfflineCache.swift",
            "Sources/MCHost/Initiative/InitiativeSetup.swift", "Sources/MCHost/Resilience/RelaunchAgent.swift",
            "Sources/MCUI/App/AppShell.swift",
        ],
        // The app's own environment: what the agents and the helpers start from. The engine
        // is handed it (`HostEngine(agentEnvironment:)`), never reads it itself.
        "ProcessInfo.processInfo.environment": [
            "Sources/mc-relay/main.swift", "Sources/MCHost/Broker/BrokerMain.swift",
            "Sources/MCHost/Git/GitHardening.swift", "Sources/MCHost/Process/LoginShellPath.swift",
            "Sources/MCHost/Process/RealProcesses.swift", "Sources/MCUI/App/HostRuntime.swift",
            "Sources/MCUI/App/LaunchOptions.swift", "Sources/MCUI/Model/Feel/FeelBudget.swift",
            "Sources/MCUI/Views/TerminalPane.swift",
            // The composition root scrubs the app's environment once for the agents' probes,
            // sign-ins and updates (ZF3 M-5) and hands it to the host runtime.
            "Sources/Octopod/OctopodApp.swift",
            // The hidden-change scan's git: Foundation `Process` passed this on implicitly
            // before FLK12 moved the scan to `Spawn.process`; the same environment, now named.
            "Sources/MCHost/Housekeeping/HiddenChangeScan.swift",
            // A default argument from before this rule. Do not add to it.
            "Sources/MCHost/Initiative/InitiativeSetup.swift",
        ],
        // The broker's real system is named by its program's `main` alone, never by default.
        "BrokerSystem = .live": [],
        // The real browser: the app, and default arguments from before this rule (each test
        // that builds `PortsModel` or `SignInModel` passes its own, see below). Do not add to them.
        "NSWorkspace.shared": [
            compositionRoot, "Sources/MCUI/Model/Git/GitPanelModel.swift", "Sources/MCUI/Model/SignIn/SignInModel.swift",
            "Sources/MCUI/Views/Artifacts/ArtifactsModel.swift", "Sources/MCUI/Views/Ports/PortsModel.swift",
            "Sources/MCUI/Views/Session/CommandOutputView.swift",
        ],
    ]

    /// Names of live factories no test may use: the app's environment and its pieces that
    /// read or signal the real system.
    static let liveOnly = [
        "AppEnvironment.live", "AccessEnvironment.live", "ReconnectTriggerSources.live", "LiveSystem.",
        "OrphanedForwards.sweep()", "OrphanedForwards.listing", "OrphanedForwards.terminate",
        "SupervisorStudioSources.live", "socket: .system",
    ]

    /// Every Swift file under `folder`, as (path relative to the repository, code without
    /// its line comments).
    static func swiftFiles(under folder: String) throws -> [(path: String, code: String)] {
        let base = root.appendingPathComponent(folder)
        let enumerator = try #require(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        var files: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }.joined(separator: "\n")
            files.append((folder + String(url.path.dropFirst(base.path.count)), code))
        }
        return files.sorted { $0.0 < $1.0 }
    }

    /// The text of every call of `name(` in `code`, up to its closing parenthesis. With
    /// `anyReceiver`, also one that is the tail of a longer name (`.locate(` on any type).
    static func calls(of name: String, in code: String, anyReceiver: Bool = false) -> [String] {
        var found: [String] = []
        var rest = Substring(code)
        while let range = rest.range(of: name + "(") {
            // Not the tail of a longer name (`FakeTmuxController(`, `HostRuntime.fake(`).
            let before = rest[..<range.lowerBound].last
            var depth = 1
            var end = range.upperBound
            while depth > 0, end < rest.endIndex {
                if rest[end] == "(" { depth += 1 } else if rest[end] == ")" { depth -= 1 }
                end = rest.index(after: end)
            }
            if anyReceiver || !(before.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." } ?? false) {
                found.append(String(rest[range.lowerBound..<end]))
            }
            rest = rest[range.upperBound...]
        }
        return found
    }

    @Test func theRealSystemIsNamedOnlyWhereItIsListed() throws {
        let sources = try Self.swiftFiles(under: "Sources")
        #expect(sources.count > 100)
        for (token, files) in Self.allowed {
            let naming = Set(sources.filter { $0.code.contains(token) }.map(\.path))
            #expect(naming.subtracting(files).isEmpty, "\(token) is named outside its list: \(naming.subtracting(files).sorted())")
            #expect(files.subtracting(naming).isEmpty, "stale entries for \(token): \(files.subtracting(naming).sorted())")
        }
    }

    @Test func noTestCanReachTheRealSystemByLeavingAnArgumentOut() throws {
        let tests = try Self.swiftFiles(under: "Tests").filter { !$0.path.hasSuffix("/LiveDefaultsTests.swift") }
        #expect(tests.count > 100)
        for file in tests {
            for live in Self.liveOnly {
                #expect(!file.code.contains(live), "\(file.path) names \(live), which only the composition root may")
            }
            // `UndoKeyMonitor.install(for:add:)` has no default either: the compiler holds it.
            for call in Self.calls(of: "ActivityMonitor.install", in: file.code) {
                #expect(call.contains("add:"), "\(file.path) installs a real event monitor: \(call.prefix(120))")
            }
            for call in Self.calls(of: "OrphanedForwards.sweep", in: file.code) {
                #expect(call.contains("listing:"), "\(file.path) sweeps the real process list")
            }
            // Only its own unit test calls the real disk's check for git, on files it made.
            if !file.path.hasSuffix("/GitCommandTests.swift") {
                #expect(!file.code.contains("GitTools.isExecutableFile"), "\(file.path) names the real disk's check for git")
            }
            for call in Self.calls(of: "locate", in: file.code, anyReceiver: true) where call.contains("lookup:") {
                #expect(call.contains("isExecutable:"), "\(file.path) locates git on the real disk: \(call.prefix(120))")
            }
            // A sign-in or a port opens the real browser unless the test names its opener.
            // `PortsModelTests` checks the default once, opening nothing.
            for name in ["PortsModel", "SignInModel"] where !file.path.hasSuffix("/PortsModelTests.swift") {
                for call in Self.calls(of: name, in: file.code) {
                    #expect(call.contains("opener:"), "\(file.path) builds a \(name) that opens the real browser: \(call.prefix(120))")
                }
            }
            #expect(!file.code.contains("HostRuntime.standard("), "\(file.path) calls the app's own host factory")
            #expect(!file.code.contains("HostRuntime.headless("), "\(file.path) calls the app's own host factory")
            for call in Self.calls(of: "HeadlessHost.launch", in: file.code) {
                #expect(call.contains("makeRuntime:"), "\(file.path) launches a headless host without naming its factory")
            }
            for name in ["HostRuntime", "TmuxController"] {
                for call in Self.calls(of: name, in: file.code) {
                    #expect(
                        call.contains("runner:") && call.contains("erver:"),
                        "\(file.path) builds a \(name) without naming its runner and its tmux server: \(call.prefix(120))")
                }
            }
        }
    }

    /// Whether `code` calls something that changes this process's environment. A name that
    /// only ends a longer one, or that a string starts with (`"setenv(`), does not count.
    static func changesEnvironment(_ code: String) -> Bool {
        ["setenv(", "unsetenv(", "putenv("].contains { name in
            code.ranges(of: name).contains { range in
                let before = code[..<range.lowerBound].last
                return !(before.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "\"" || $0 == "'" } ?? false)
            }
        }
    }

    /// No code changes the process's own environment. A child started without an explicit
    /// environment (Foundation's `Process`, as in `GitFixture.run`) is handed `environ`
    /// itself, and `setenv`/`unsetenv` on another thread may free or move it while
    /// `posix_spawn` copies it: the spawn then fails with EFAULT ("Bad address"). Tests run
    /// in parallel in one process, so one test's `setenv` broke another's git (FLK8).
    @Test func noCodeChangesTheProcessEnvironment() throws {
        let files = try Self.swiftFiles(under: "Sources") + Self.swiftFiles(under: "Tests")
            .filter { !$0.path.hasSuffix("/LiveDefaultsTests.swift") }
        #expect(files.count > 200)
        for file in files {
            #expect(!Self.changesEnvironment(file.code), "\(file.path) changes the process environment")
        }
    }

    @Test func theEnvironmentScanReadsCallsNotMentions() {
        for call in ["setenv(\"A\", \"1\", 1)", "x; unsetenv(name)", "Darwin.setenv(a, b, 1)", "putenv(p)"] {
            #expect(Self.changesEnvironment(call), "\(call)")
        }
        for mention in ["\"setenv('API_TOKEN', 'X', 1)\"", "mySetenv(a)", "x.unsetenvFoo(1)", "my_putenv(p)"] {
            #expect(!Self.changesEnvironment(mention), "\(mention)")
        }
    }

    @Test func theScanReadsCallsAndSkipsComments() throws {
        let code = """
            let a = TmuxController(runner: fake, tmux: URL(fileURLWithPath: "/t"), server: "s")
            let b = FakeTmuxController(nothing)
            let c = HostRuntime.fake(paths: p)
            let d = TmuxController(
                runner: r)
            """
        #expect(Self.calls(of: "TmuxController", in: code) == [
            "TmuxController(runner: fake, tmux: URL(fileURLWithPath: \"/t\"), server: \"s\")", "TmuxController(\n    runner: r)",
        ])
        #expect(Self.calls(of: "HostRuntime", in: code).isEmpty)
        #expect(Self.calls(of: "HeadlessHost.launch", in: "HeadlessHost.launch(options: x").count == 1)
        // `.locate(lookup:` on any receiver, and only calls that name a lookup.
        let located = Self.calls(of: "locate", in: "let t = .locate(lookup: r)\nlet u = GitTools.locate(lookup: r, isExecutable: f)", anyReceiver: true)
        #expect(located == ["locate(lookup: r)", "locate(lookup: r, isExecutable: f)"])
        #expect(Self.calls(of: "locate", in: "x.locate(lookup: r)").isEmpty)
    }
}
