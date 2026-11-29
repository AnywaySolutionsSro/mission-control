import Darwin
import Foundation

/// Launcher mode: starts the broker again as a process of its own.
///
/// The copy leads a new session (`POSIX_SPAWN_SETSID`), so it has no controlling terminal and
/// is in no process group of the app. Its stdin, stdout and stderr are `/dev/null`, it
/// inherits no other descriptor, and no signal is ignored or blocked because the launcher's
/// parent ignored or blocked it. The launcher then exits, which leaves the copy a child of
/// launchd: nothing that happens to the app reaches it.
///
/// **Readiness.** The launcher gives the copy the write end of a pipe as descriptor 3 and
/// passes `--report-ready`. The copy writes one byte there: the `BrokerStatus` with which it
/// started (0: its socket is bound and its agent runs) or failed to. The launcher returns
/// that byte as its own exit status, so whoever started it learns the reason at once.
enum BrokerDetach {
    /// One process to start.
    struct Request: Equatable, Sendable {
        let executable: String
        /// The whole argument array, the program's name first.
        let arguments: [String]
        let environment: [String: String]
        /// `posix_spawn` attribute flags.
        let flags: Int32
        /// A descriptor of this process that the new one gets as `readyDescriptor`.
        let ready: Int32?
    }

    /// Starts the process and returns its pid.
    typealias Spawner = @Sendable (Request) throws(TransportFailure) -> Int32

    static let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
    /// Where a broker started with `--report-ready` writes its status.
    static let readyDescriptor: Int32 = 3

    /// Starts `executable` with `arguments`, without `--detach` and with `--report-ready`,
    /// and returns the status the copy reports within `readyTimeout`: `spawnFailed` when it
    /// ended without a word, `notReady` when it said nothing in time. The copy gets
    /// `environment` without what an agent must never see (`AgentEnvironment.scrubbed`).
    static func relaunchDetached(
        _ arguments: BrokerArguments, executable: URL, environment: [String: String], readyTimeout: Duration, spawn: Spawner
    ) throws(TransportFailure) -> Int32 {
        let path = executable.path
        guard Spawn.isExecutableFile(path) else { throw .notExecutable(path) }
        var opened: [Int32] = []
        let pipe = try Spawn.pipe(&opened)
        defer { close(pipe.read) }
        do {
            _ = try spawn(
                Request(
                    executable: path, arguments: arguments.argv(detach: false, reportsReady: true),
                    environment: AgentEnvironment.scrubbed(environment, path: nil), flags: flags, ready: pipe.write))
        } catch {
            close(pipe.write)
            throw error
        }
        // Only the copy holds the write end now: when it ends without a word, the read ends too.
        close(pipe.write)
        return reportedStatus(pipe.read, within: readyTimeout)
    }

    /// The byte a broker wrote to the other end of `descriptor`.
    static func reportedStatus(_ descriptor: Int32, within timeout: Duration) -> Int32 {
        let (seconds, attoseconds) = timeout.components
        let milliseconds = Int32(clamping: seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
        guard Spawn.isReadable(descriptor, withinMilliseconds: milliseconds) else { return BrokerStatus.notReady }
        var byte: UInt8 = 0
        guard Spawn.retrying({ read(descriptor, &byte, 1) }) == 1 else { return BrokerStatus.spawnFailed }
        return Int32(byte)
    }

    /// Writes `status` as one byte to `descriptor` and closes it. Only a pipe is written to:
    /// a broker that was given `--report-ready` without the launcher's pipe touches nothing.
    static func report(_ status: Int32, to descriptor: Int32) {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { return }
        var byte = UInt8(clamping: status)
        _ = Spawn.retrying { write(descriptor, &byte, 1) }
        close(descriptor)
    }

    /// `posix_spawn` with an argument array, never a shell.
    static func spawnDetached(_ request: Request) throws(TransportFailure) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        try Spawn.check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try Spawn.check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try Spawn.check(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0))
        try Spawn.check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
        // A copy of the pipe at 3 or above: when this process was itself started with 0, 1
        // or 2 closed, the pipe may sit there, and the three opens above would replace it.
        var high: Int32 = -1
        defer { if high >= 0 { close(high) } }
        if let ready = request.ready {
            high = fcntl(ready, F_DUPFD_CLOEXEC, readyDescriptor)
            try Spawn.checkErrno(high)
            try Spawn.check(posix_spawn_file_actions_adddup2(&actions, high, readyDescriptor))
        }
        // The broker keeps no folder busy; the agent gets its own working directory.
        try Spawn.check(posix_spawn_file_actions_addchdir(&actions, "/"))

        var attributes: posix_spawnattr_t?
        try Spawn.check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var none = sigset_t()
        var all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        try Spawn.check(posix_spawnattr_setsigmask(&attributes, &none))
        try Spawn.check(posix_spawnattr_setsigdefault(&attributes, &all))
        try Spawn.check(posix_spawnattr_setflags(&attributes, Int16(request.flags)))

        let argv = request.arguments.map { strdup($0) } + [nil]
        let environment: [String] = request.environment.map { "\($0.key)=\($0.value)" }.sorted()
        let envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        try Spawn.check(posix_spawn(&pid, request.executable, &actions, &attributes, argv, envp))
        return pid
    }
}
