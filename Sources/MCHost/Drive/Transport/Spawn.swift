import Darwin
import Foundation

/// Starts an agent's process and collects it: the system calls under `SubprocessTransport`.
///
/// Never a shell. The executable is a path, the arguments an array, and the environment is
/// the spec's and nothing else.
enum Spawn {
    /// A started child: its id and our ends of its three pipes.
    typealias Child = (pid: Int32, stdin: Int32, stdout: Int32, stderr: Int32)

    /// Starts `spec` as the leader of a new process group, with pipes on its stdin, stdout
    /// and stderr and no other descriptor of this process.
    ///
    /// The caller owns the three returned descriptors: `stdin` to write (see
    /// `prepareForWriting`), the other two to read.
    ///
    /// A `background` child starts suspended and runs its first instruction only once it is
    /// at background priority (`lowerPriority`), so nothing it forks starts at normal priority.
    /// Darwin's spawn attributes have no nice value. A child whose priority cannot be set is
    /// killed and collected, and the call fails.
    static func process(
        _ spec: TransportSpec, background: Bool = false, lowerPriority: (pid_t) -> Int32 = Spawn.lowerPriority
    ) throws(TransportFailure) -> Child {
        // A test that did not opt in never runs a real process (`RealProcesses`).
        guard !RealProcesses.refused else { throw .spawnFailed(errno: EPERM) }
        let path = spec.executable.path(percentEncoded: false)
        guard isExecutableFile(path) else { throw .notExecutable(path) }
        let directory = spec.workingDirectory.path(percentEncoded: false)
        let arguments = [path] + spec.arguments
        let environment = spec.environment.map { "\($0.key)=\($0.value)" }.sorted()
        // A NUL would silently cut a string short, and "=" in a name would set another variable.
        guard (arguments + environment + [directory]).allSatisfy({ !$0.utf8.contains(0) }),
            spec.environment.keys.allSatisfy({ !$0.isEmpty && !$0.contains("=") })
        else { throw .spawnFailed(errno: EINVAL) }

        var opened: [Int32] = []
        var kept: Set<Int32> = []
        defer { for descriptor in opened where !kept.contains(descriptor) { close(descriptor) } }
        let input = try pipe(&opened)
        let output = try pipe(&opened)
        let errors = try pipe(&opened)
        try prepareForWriting(input.write)

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try configure(&actions, stdio: [input.read, output.write, errors.write], directory: directory)
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try configure(&attributes, suspended: background)

        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, path, &actions, &attributes, argv, envp))
        if background { try resume(pid, lowerPriority) }

        kept = [input.write, output.read, errors.read]
        return (pid, input.write, output.read, errors.read)
    }

    /// A pipe whose ends no other child of this process inherits. Both ends are added to `opened`.
    ///
    /// macOS has no `pipe2`, so close-on-exec is set a moment after the pipe exists. A child
    /// that another thread forks in between would inherit both ends. Nothing in the host forks:
    /// every child is started with `posix_spawn` and `POSIX_SPAWN_CLOEXEC_DEFAULT` (here and in
    /// Foundation's `Process`), which closes them whatever the flag says.
    static func pipe(_ opened: inout [Int32]) throws(TransportFailure) -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        try checkErrno(Darwin.pipe(&ends))
        opened += ends
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        return (ends[0], ends[1])
    }

    /// Makes the write end of the agent's stdin safe to write to: a write to a vanished reader
    /// fails with `EPIPE` instead of raising `SIGPIPE` in the host, and a write to a full pipe
    /// returns instead of blocking for as long as the agent does not read.
    static func prepareForWriting(_ descriptor: Int32) throws(TransportFailure) {
        try checkErrno(fcntl(descriptor, F_SETNOSIGPIPE, 1))
        try checkErrno(fcntl(descriptor, F_SETFL, O_NONBLOCK))
    }

    /// The child's descriptors 0, 1 and 2, and its working directory.
    private static func configure(
        _ actions: inout posix_spawn_file_actions_t?, stdio: [Int32], directory: String
    ) throws(TransportFailure) {
        for (target, source) in stdio.enumerated() {
            try check(posix_spawn_file_actions_adddup2(&actions, source, Int32(target)))
        }
        try check(posix_spawn_file_actions_addchdir(&actions, directory))
    }

    /// Its own process group, so the whole tree can be signalled; nothing inherited but 0, 1
    /// and 2; no signal ignored or blocked just because this process ignores or blocks it; and,
    /// when `suspended`, stopped before its first instruction.
    private static func configure(_ attributes: inout posix_spawnattr_t?, suspended: Bool) throws(TransportFailure) {
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var none = sigset_t()
        var all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        try check(posix_spawnattr_setsigmask(&attributes, &none))
        try check(posix_spawnattr_setsigdefault(&attributes, &all))
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
            | (suspended ? POSIX_SPAWN_START_SUSPENDED : 0)
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
    }

    /// The nice value of a background child, unless this process already runs nicer: an
    /// unprivileged process cannot give a child a lower one than its own.
    static let backgroundNice: Int32 = 10

    /// Puts the suspended child `pid` at `backgroundNice` in the Darwin background band, then
    /// lets it run. Returns 0, or the error number of the call that failed.
    static func lowerPriority(_ pid: pid_t) -> Int32 {
        let nice = max(backgroundNice, getpriority(PRIO_PROCESS, 0))
        guard setpriority(PRIO_PROCESS, id_t(pid), nice) == 0,
              setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG) == 0,
              kill(pid, SIGCONT) == 0
        else { return errno }
        return 0
    }

    /// Lowers the suspended child's priority and lets it run; fails closed, killing and
    /// collecting a child that could not be lowered, so it never runs at normal priority.
    private static func resume(_ pid: pid_t, _ lowerPriority: (pid_t) -> Int32) throws(TransportFailure) {
        let code = lowerPriority(pid)
        guard code == 0 else {
            kill(pid, SIGKILL)
            _ = reap(pid)
            throw .spawnFailed(errno: code)
        }
    }

    /// A regular file this user may execute. A folder passes `access` too, so the type is checked.
    static func isExecutableFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
    }

    // MARK: Results

    /// For calls that return an error number (the `posix_spawn` family).
    static func check(_ code: Int32) throws(TransportFailure) {
        guard code == 0 else { throw .spawnFailed(errno: code) }
    }

    /// For calls that return -1 and set `errno`.
    static func checkErrno(_ result: Int32) throws(TransportFailure) {
        guard result >= 0 else { throw .spawnFailed(errno: errno) }
    }

    /// Repeats `call` while a signal interrupts it.
    static func retrying(_ call: () -> Int) -> Int {
        var result: Int
        repeat {
            result = call()
        } while result < 0 && errno == EINTR
        return result
    }

    // MARK: The running process

    /// When the kernel started `pid`, or nil when there is no such process. Together with
    /// the pid and the group this tells a process from a later one that got the same pid.
    static func startTime(of pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }

    /// Waits until child `pid` has exited, without collecting it: it stays a zombie, so its
    /// pid, which is also its group's id, cannot be given to another process yet. False when
    /// `pid` is not a child that can be waited for; then nothing is known about the id.
    static func awaitExit(_ pid: Int32) -> Bool {
        var info = siginfo_t()
        return retrying { Int(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)) } == 0
    }

    /// Collects exited child `pid` and returns its wait status, or nil when it cannot be collected.
    static func reap(_ pid: Int32) -> Int32? {
        var status: Int32 = 0
        guard retrying({ Int(waitpid(pid, &status, 0)) }) == Int(pid) else { return nil }
        return status
    }

    /// How many bytes `read` asks for at a time.
    static let chunkBytes = 64 << 10
    /// How much is still read from a pipe once the process has exited. What the process
    /// itself wrote is at most one pipe (64 KiB); anything beyond comes from a descendant
    /// that left the group and kept the pipe.
    static let bytesAfterExit = 1 << 20

    /// Reads `descriptor` until its end, handing each chunk to `sink` on the calling thread.
    ///
    /// `exited` becomes readable (its other end is closed) when the process is gone. From then
    /// on only what is already in the pipe is read, and at most `bytesAfterExit` of it, so a
    /// descendant that still holds the pipe can neither keep the stream open nor feed it.
    static func pump(_ descriptor: Int32, exited: Int32, _ sink: (UnsafeRawBufferPointer) -> Void) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkBytes, alignment: 1)
        defer { buffer.deallocate() }
        var polled = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0), pollfd(fd: exited, events: Int16(POLLIN), revents: 0)]
        var allowance = Int.max
        while allowance > 0 {
            _ = retrying { Int(poll(&polled, 2, -1)) }
            if polled[1].revents != 0 { allowance = min(allowance, bytesAfterExit) }
            guard polled[0].revents != 0 else { break }
            let count = retrying { read(descriptor, buffer.baseAddress, buffer.count) }
            guard count > 0 else { break }
            sink(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            allowance -= count
        }
    }

    /// Whether `descriptor` becomes readable within the given time. For the exit signal:
    /// whether the process is known to have exited.
    static func isReadable(_ descriptor: Int32, withinMilliseconds limit: Int32) -> Bool {
        var polled = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)]
        return retrying { Int(poll(&polled, 1, limit)) } > 0
    }

    /// Waits until `descriptor` takes more bytes. False when the process exited first.
    static func waitWritable(_ descriptor: Int32, exited: Int32) -> Bool {
        var polled = [pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0), pollfd(fd: exited, events: Int16(POLLIN), revents: 0)]
        return retrying { Int(poll(&polled, 2, -1)) } > 0 && polled[1].revents == 0
    }
}
