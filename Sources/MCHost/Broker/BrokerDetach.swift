import Darwin
import Foundation

/// Launcher mode: starts the broker again as a process of its own.
///
/// The copy leads a new session (`POSIX_SPAWN_SETSID`), so it has no controlling terminal and
/// is in no process group of the app. Its stdin, stdout and stderr are `/dev/null`, it
/// inherits no other descriptor, and no signal is ignored or blocked because the launcher's
/// parent ignored or blocked it. The launcher then exits, which leaves the copy a child of
/// launchd: nothing that happens to the app reaches it.
enum BrokerDetach {
    /// One process to start.
    struct Request: Equatable, Sendable {
        let executable: String
        /// The whole argument array, the program's name first.
        let arguments: [String]
        let environment: [String: String]
        /// `posix_spawn` attribute flags.
        let flags: Int32
    }

    /// Starts the process and returns its pid.
    typealias Spawner = @Sendable (Request) throws(TransportFailure) -> Int32

    static let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF

    /// Starts `executable` with `arguments`, without `--detach`, and returns its pid. The copy
    /// gets `environment` without what an agent must never see (`AgentEnvironment.scrubbed`).
    static func relaunchDetached(
        _ arguments: BrokerArguments, executable: URL, environment: [String: String], spawn: Spawner
    ) throws(TransportFailure) -> Int32 {
        let path = executable.path
        guard Spawn.isExecutableFile(path) else { throw .notExecutable(path) }
        return try spawn(
            Request(
                executable: path, arguments: arguments.argv(detach: false),
                environment: AgentEnvironment.scrubbed(environment, path: nil), flags: flags))
    }

    /// `posix_spawn` with an argument array, never a shell.
    static func spawnDetached(_ request: Request) throws(TransportFailure) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        try Spawn.check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try Spawn.check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try Spawn.check(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0))
        try Spawn.check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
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
