import Darwin
import Foundation
import Synchronization

/// Why a broker was not started.
public enum BrokerLaunchFailure: Error, Equatable, Sendable {
    /// The arguments are not a broker's, or name another data folder than the launcher's.
    case invalidArguments
    /// An agent argument carries a credential. Every user of the Mac can read a process's
    /// arguments, so nothing is started.
    case secretInArguments
    /// No broker of this build is installed at the path.
    case notInstalled(String)
    /// The launcher program could not be run.
    case launcher(TransportFailure)
    /// The launcher's exit status (`BrokerStatus`): 64 the arguments were refused, 69 no
    /// word within its 10 s, 70 the agent could not be started, 71 the copy could not be
    /// started, 73 the folder (it may already hold a journal), the journal or the socket
    /// cannot be used, 75 another broker has the session; 128 + n when signal n ended the
    /// launcher. 74 is a broker's own last status and never a launcher's.
    case status(Int32)
    /// The launcher did not return in time. Its copy may still come up: a scan finds it.
    case timedOut
}

/// One run of the installed `octopod-agentd` in launcher mode.
public struct BrokerLaunchRequest: Sendable, Equatable {
    public let executable: URL
    /// The whole argument array, the program's name first.
    public let arguments: [String]
    /// The launcher's whole environment, which is what the agent gets.
    public let environment: [String: String]

    public init(executable: URL, arguments: [String], environment: [String: String]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    /// Whether the program can be given all of this as it is. A NUL would cut a string short
    /// (and Foundation's `Process` aborts on one), and a variable's name is not empty and
    /// holds no `=`, or it would set another variable.
    var isWellFormed: Bool {
        let texts = [executable.path] + arguments + environment.keys + environment.values
        return texts.allSatisfy { !$0.utf8.contains(0) } && environment.keys.allSatisfy { !$0.isEmpty && !$0.contains("=") }
    }
}

/// Starts a session's broker: it runs the installed `octopod-agentd-<build>` with
/// `--detach`, and that program returns the status with which its detached copy started
/// (the readiness byte, see `BrokerDetach`). The socket is never polled for.
///
/// - **The agent's environment is the launcher's environment**, never an argument: it is
///   `arguments.agent.environment` through `AgentEnvironment.scrubbed`, so no API key and
///   no other home reaches the agent, and `CLAUDE_CONFIG_DIR` stays.
/// - **No secret in an argument.** An agent argument that holds the value of a
///   credential-like variable, or sets one, refuses the launch.
/// - **Bounded.** The wait for the launcher ends after `timeout` on the injected clock.
public struct BrokerLauncher: Sendable {
    /// Runs the program to its end and returns its exit status. It must end when its task
    /// is cancelled.
    public typealias Runner = @Sendable (BrokerLaunchRequest) async -> Result<Int32, TransportFailure>

    /// The launcher itself waits 10 s for its copy; this is the bound on the launcher.
    public static let defaultTimeout: Duration = .seconds(15)
    /// A variable whose name holds one of these words is a credential.
    static let secretWords: Set<String> = ["KEY", "KEYS", "TOKEN", "TOKENS", "SECRET", "SECRETS", "PASSWORD", "CREDENTIAL", "CREDENTIALS"]
    /// A value shorter than this is not searched for: it would match by accident.
    static let minSecretBytes = 8

    public let paths: BrokerPaths
    let runner: Runner
    let clock: BrokerClock
    let timeout: Duration

    public init(
        paths: BrokerPaths, runner: @escaping Runner = BrokerLauncher.run, clock: BrokerClock = .live,
        timeout: Duration = BrokerLauncher.defaultTimeout
    ) {
        self.paths = paths
        self.runner = runner
        self.clock = clock
        self.timeout = timeout
    }

    /// Starts the broker for `arguments` and returns once its socket is bound and its agent
    /// runs. Nothing is started unless the arguments read back as a broker's, name this
    /// launcher's data folder, carry no credential, and the build is installed.
    public func launch(_ arguments: BrokerArguments, build: String) async throws(BrokerLaunchFailure) {
        let argv = arguments.argv(detach: true)
        let executable = paths.installedBinary(build: Self.buildName(build))
        let request = BrokerLaunchRequest(
            executable: executable, arguments: argv, environment: AgentEnvironment.scrubbed(arguments.agent.environment, path: nil))
        guard (try? BrokerArguments.parse(argv)) != nil, arguments.dataRoot.path == paths.dataRoot.path, request.isWellFormed else {
            throw .invalidArguments
        }
        guard !Self.carriesSecret(arguments) else { throw .secretInArguments }
        guard Self.isInstalled(executable.path) else { throw .notInstalled(executable.path) }
        let runner = runner
        guard let result = await BrokerDeadline.first(within: timeout, clock: clock, { await runner(request) }) else { throw .timedOut }
        switch result {
        case .failure(let failure): throw .launcher(failure)
        case .success(let status): guard status == BrokerStatus.ok else { throw .status(status) }
        }
    }

    /// A regular file of this user that it may execute and nobody else may change, in a
    /// folder only this user can enter. A link is not followed.
    static func isInstalled(_ path: String) -> Bool {
        var info = stat()
        return SystemJournalFiles.isPrivateDirectory((path as NSString).deletingLastPathComponent)
            && lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_mode & 0o022 == 0
            && access(path, X_OK) == 0
    }

    /// Whether an agent argument holds a credential: the value of a variable whose name
    /// says it is one, or an assignment to an API-key variable.
    static func carriesSecret(_ arguments: BrokerArguments) -> Bool {
        let secrets = arguments.agent.environment.filter { isSecretName($0.key) && $0.value.utf8.count >= minSecretBytes }.map(\.value)
        return arguments.agent.arguments.contains { argument in
            assignsSecret(argument) || secrets.contains { argument.contains($0) }
        }
    }

    /// `NAME=value` where the name is a credential that an agent's environment never holds
    /// (`ANTHROPIC_API_KEY=…`).
    static func assignsSecret(_ argument: String) -> Bool {
        guard let equals = argument.firstIndex(of: "=") else { return false }
        let name = String(argument[..<equals])
        return isSecretName(name) && AgentEnvironment.scrubbed([name: ""], path: nil).isEmpty
    }

    /// A variable name with a word that says its value is a credential: `ANTHROPIC_API_KEY`,
    /// `GH_TOKEN`. A word is what stands between two `_`, so `MONKEY` is none.
    static func isSecretName(_ name: String) -> Bool {
        name.uppercased().split(separator: "_").contains { secretWords.contains(String($0)) }
    }

    // MARK: The real program

    /// Runs the program with Foundation's `Process`: an argument array, the request's
    /// environment and nothing else, `/` as its folder and `/dev/null` on its stdio. A
    /// program that a signal ended reports 128 plus the signal. Cancelling the task ends it.
    public static let run: Runner = { request in await LauncherProcess().run(request) }

    private final class LauncherProcess: @unchecked Sendable {
        private struct State {
            var launched = false
            var cancelled = false
        }

        private let process = Process()
        private let state = Mutex(State())

        func run(_ request: BrokerLaunchRequest) async -> Result<Int32, TransportFailure> {
            guard request.isWellFormed else { return .failure(.spawnFailed(errno: EINVAL)) }
            process.executableURL = request.executable
            process.arguments = Array(request.arguments.dropFirst())
            process.environment = request.environment
            process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    process.terminationHandler = { ended in
                        let status = ended.terminationStatus
                        continuation.resume(returning: .success(ended.terminationReason == .exit ? status : 128 + status))
                    }
                    if let failure = start(request) { continuation.resume(returning: .failure(failure)) }
                }
            } onCancel: {
                // Only a started program can be ended; one not started yet never starts.
                let launched = state.withLock { state in
                    state.cancelled = true
                    return state.launched
                }
                if launched { process.terminate() }
            }
        }

        /// Starts the program unless the task was cancelled first. Nil when it runs.
        private func start(_ request: BrokerLaunchRequest) -> TransportFailure? {
            state.withLock { state in
                guard !state.cancelled else { return fail(.spawnFailed(errno: ECANCELED)) }
                // A test that did not opt in never runs a real process (`RealProcesses`).
                guard !RealProcesses.refused else { return fail(.spawnFailed(errno: EPERM)) }
                guard (try? process.run()) != nil else { return fail(.notExecutable(request.executable.path)) }
                state.launched = true
                return nil
            }
        }

        /// The program does not run, so nothing will call the termination handler.
        private func fail(_ failure: TransportFailure) -> TransportFailure {
            process.terminationHandler = nil
            return failure
        }
    }
}
