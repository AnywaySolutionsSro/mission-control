import Foundation
import MCProtocol

/// One run of a hook test, as the runner gets it: never a shell string of the host's own,
/// only `/bin/sh -c <the config's command>` with the sample on stdin, in a folder and an
/// environment given whole.
struct HookProcessCall: Equatable, Sendable {
    let executable: URL
    let args: [String]
    let stdin: Data
    /// The child's whole environment: nothing else is inherited.
    let environment: [String: String]
    let cwd: URL
}

/// What one hook process came to. `status` is nil when it did not exit by itself: killed at
/// the timeout (`timedOut`), or never started.
struct HookProcessOutput: Equatable, Sendable {
    let status: Int32?
    let timedOut: Bool
    /// At most the bytes the call allowed, each.
    let stdout: Data
    let stderr: Data
}

/// Runs a hook test's process. `ProcessRunning` cannot be used: it has no working folder,
/// no environment of the call's own, no process group to kill at a timeout, and it throws
/// away the output of a process it stopped.
protocol HookProcessRunning: Sendable {
    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput
}

/// Runs one of the user's hooks against a sample, as the agent would (spec §15.3, ruling
/// R25): `/bin/sh -c <command>` as the user, unsandboxed, with the sample on stdin, the agent
/// environment without API keys (`AgentEnvironment.scrubbed`), in a new empty folder that is
/// removed afterwards. After `timeout` its process group is killed. Its output is kept up
/// to `maxOutputBytes` per stream and shown up to `shownBytes`, cleaned and redacted.
struct HookTestRunner: Sendable {
    static let timeout: Duration = .seconds(10), maxOutputBytes = 64 << 10, shownBytes = 8 << 10
    static let shell = URL(fileURLWithPath: "/bin/sh")
    static let noFolder = "The host could not make an empty folder to run it in, so it did not run."

    struct Result: Equatable, Sendable {
        /// The exit status; nil when it did not exit by itself (killed, or never started).
        let status: Int32?
        let timedOut: Bool
        /// Wall time, to the hundredth of a second.
        let seconds: Double
        /// What it printed, at most `shownBytes` each, cleaned and redacted.
        let stdout: String
        let stderr: String
        /// The host's one sentence on the reply's shape (`HookReplyShape.verdict`).
        let verdict: String
    }

    let runner: any HookProcessRunning
    let makeDirectory: @Sendable () throws -> URL
    let environment: [String: String]

    /// `environment` is scrubbed again here, so no caller can hand a hook an API key.
    init(runner: any HookProcessRunning, makeDirectory: @escaping @Sendable () throws -> URL, environment: [String: String]) {
        self.runner = runner
        self.makeDirectory = makeDirectory
        self.environment = AgentEnvironment.scrubbed(environment, path: nil)
    }

    func run(command: String, sample: String, agent: AgentKind, event: String) async -> Result {
        guard let folder = try? makeDirectory(), Self.isEmptyFolder(folder) else {
            return Result(status: nil, timedOut: false, seconds: 0, stdout: "", stderr: "", verdict: Self.noFolder)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let call = HookProcessCall(
            executable: Self.shell, args: ["-c", command], stdin: Data(sample.utf8), environment: environment, cwd: folder)
        let clock = ContinuousClock()
        let started = clock.now
        let output = await runner.run(call, timeout: Self.timeout, maxOutputBytes: Self.maxOutputBytes)
        let elapsed = started.duration(to: clock.now)
        let stdout = String(decoding: output.stdout.prefix(Self.maxOutputBytes), as: UTF8.self)
        let status = output.timedOut ? nil : output.status
        let verdict = output.status == nil && !output.timedOut
            ? HookReplyShape.notStarted : HookReplyShape.verdict(stdout: stdout, status: status, agent: agent, event: event)
        return Result(
            status: status, timedOut: output.timedOut, seconds: Self.seconds(elapsed), stdout: Self.shown(stdout),
            stderr: Self.shown(String(decoding: output.stderr.prefix(Self.maxOutputBytes), as: UTF8.self)), verdict: verdict)
    }

    /// Output as it is shown: hidden characters removed, then anything shaped like a secret
    /// redacted line by line, then cut to `shownBytes`.
    static func shown(_ text: String) -> String {
        SupervisorText.bounded(ConfigRedactor.redact(SupervisorText.clean(text, maxBytes: maxOutputBytes)), maxBytes: shownBytes)
    }

    static func seconds(_ duration: Duration) -> Double {
        let (whole, fraction) = duration.components
        return ((Double(whole) + Double(fraction) / 1e18) * 100).rounded() / 100
    }

    /// A real folder (not a link) with nothing in it.
    static func isEmptyFolder(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)))?.isEmpty == true
    }

    /// A new folder under `parent`, mode 0700, with a name nobody else picked.
    static func newFolder(in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent("octopod-hook-test-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }
}
