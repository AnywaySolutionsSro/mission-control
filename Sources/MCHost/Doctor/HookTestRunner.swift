import Foundation
import MCProtocol

/// One run of a hook test, as the runner gets it: never a shell string of the host's own,
/// only `/bin/sh -c <the config's command>` with the sample on stdin, in a folder and an
/// environment given whole.
public struct HookProcessCall: Equatable, Sendable {
    public let executable: URL
    public let args: [String]
    public let stdin: Data
    /// The child's whole environment: nothing else is inherited.
    public let environment: [String: String]
    public let cwd: URL

    public init(executable: URL, args: [String], stdin: Data, environment: [String: String], cwd: URL) {
        self.executable = executable
        self.args = args
        self.stdin = stdin
        self.environment = environment
        self.cwd = cwd
    }
}

/// What one hook process came to. `status` is nil when it did not exit by itself: killed at
/// the timeout (`timedOut`), or never started.
public struct HookProcessOutput: Equatable, Sendable {
    public let status: Int32?
    public let timedOut: Bool
    /// At most the bytes the call allowed, each.
    public let stdout: Data
    public let stderr: Data

    public init(status: Int32?, timedOut: Bool, stdout: Data, stderr: Data) {
        self.status = status
        self.timedOut = timedOut
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs a hook test's process. `ProcessRunning` cannot be used: it has no working folder,
/// no environment of the call's own, no process group to kill at a timeout, and it throws
/// away the output of a process it stopped.
public protocol HookProcessRunning: Sendable {
    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput
}

/// Runs one of the user's hooks against a sample, as the agent would (spec §15.3, ruling
/// R25): `/bin/sh -c <command>` as the user, unsandboxed, with the sample on stdin (its `cwd`
/// set to the run folder), the agent environment (`AgentEnvironment.scrubbed`: a denylist of
/// API keys and agent variables, as a session gets it), in a new empty folder that is removed
/// afterwards. After `timeout` its process group is killed. Its output is kept up to
/// `maxOutputBytes` per stream and shown up to `shownBytes`, cleaned and redacted.
struct HookTestRunner: Sendable {
    static let timeout: Duration = .seconds(HookTestLimits.timeoutSeconds), maxOutputBytes = 64 << 10, shownBytes = 8 << 10
    static let shell = URL(fileURLWithPath: "/bin/sh")
    static let noFolder = "The host could not make an empty folder to run it in, so it did not run."
    static let badSample = "The sample is not a JSON object, so it did not run."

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
        guard let stdin = Self.stdin(sample, in: folder) else {
            return Result(status: nil, timedOut: false, seconds: 0, stdout: "", stderr: "", verdict: Self.badSample)
        }
        let call = HookProcessCall(executable: Self.shell, args: ["-c", command], stdin: stdin, environment: environment, cwd: folder)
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

    /// The sample with its `cwd` set to the run folder, as the agent would send it; nil for a
    /// sample that is not a JSON object.
    static func stdin(_ sample: String, in folder: URL) -> Data? {
        guard case .object(var fields)? = try? JSONDecoder().decode(JSONValue.self, from: Data(sample.utf8)) else { return nil }
        let path = folder.path(percentEncoded: false)
        fields["cwd"] = .string(path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path)
        return Data(HookReplyShape.encode(.object(fields)).utf8)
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

    /// A new folder under `parent` (made 0700 when missing), mode 0700, with a name nobody
    /// else picked.
    static func newFolder(in parent: URL) throws -> URL {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = parent.appendingPathComponent("octopod-hook-test-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }
}
