import Foundation
import Testing
@testable import MCHost

/// A temp folder holding one throwaway `/bin/sh` script; removed with the value.
final class ScriptSandbox: Sendable {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("f2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func file(_ name: String, _ text: String, mode: Int) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    /// Lets a script that waits with `SubprocessTransportTests.untilGo` go on.
    func go() throws {
        _ = try file("go", "", mode: 0o600)
    }

    func spec(_ body: String, arguments: [String] = [], environment: [String: String] = ["PATH": "/usr/bin:/bin"]) throws -> TransportSpec {
        let script = try file("agent-\(UUID().uuidString).sh", "#!/bin/sh\n" + body + "\n", mode: 0o700)
        return TransportSpec(executable: script, arguments: arguments, environment: environment, workingDirectory: folder)
    }
}

/// One started transport and the events it has not handed out yet.
final class RunningScript {
    let sandbox: ScriptSandbox
    let transport: SubprocessTransport
    private var iterator: AsyncStream<TransportEvent>.Iterator

    init(_ body: String, limits: SubprocessTransport.Limits = .init()) throws {
        sandbox = try ScriptSandbox()
        transport = SubprocessTransport(try sandbox.spec(body), limits: limits)
        iterator = try transport.start().makeAsyncIterator()
    }

    func next() async -> TransportEvent? { await iterator.next() }

    func nextLine() async -> String? {
        guard case .line(let data) = await next() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The next line, when it is a process id.
    func nextPid() async -> Int32? {
        await nextLine().flatMap { Int32($0) }
    }

    func rest() async -> [TransportEvent] {
        var events: [TransportEvent] = []
        while let event = await next() { events.append(event) }
        return events
    }
}

/// F2: the one real process transport. Every fake agent is a `/bin/sh` script in a temp folder.
@Suite(.realProcesses, .timeLimit(.minutes(2)))
struct SubprocessTransportTests {
    static func line(_ text: String) -> TransportEvent { .line(Data(text.utf8)) }

    /// Starts a script whose background jobs get process groups of their own. The shell now
    /// and then complains on stderr that a job's group was already set (it sets it from both
    /// sides), so stderr is closed off first.
    static let jobControl = "exec 2>/dev/null\nset -m\n"

    /// A script waits here until the test calls `ScriptSandbox.go()`: what happens next then
    /// follows what the test saw, never a time that a busy machine can outlast.
    static let untilGo = "until [ -e go ]; do sleep 0.05; done"

    /// Bigger than a pipe holds: a write of it is still under way when the agent has read
    /// its first byte (`head -c 1`), and cannot end while nobody reads the rest.
    static let pipeful = Data(repeating: 0x61, count: 1 << 20)

    static func exited(_ status: Int32?, signal: Int32? = nil, _ reason: AgentExit.Reason, stderr: String = "") -> TransportEvent {
        .exited(AgentExit(status: status, signal: signal, reason: reason, stderrTail: stderr))
    }

    func run(script: String, limits: SubprocessTransport.Limits = .init()) async throws -> [TransportEvent] {
        try await RunningScript(script, limits: limits).rest()
    }

    func lines(of script: String) async throws -> [String] {
        try await run(script: script).compactMap { event in
            guard case .line(let data) = event else { return nil }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }

    /// True once `condition` holds; false when it does not within ten seconds. A new script's
    /// first run can take a while (the system checks it), so nothing here waits a fixed time.
    static func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    /// A killed process is a zombie until its parent collects it, so "gone" can take a moment.
    static func isGone(_ pid: Int32) async throws -> Bool {
        try await eventually { kill(pid, 0) == -1 && errno == ESRCH }
    }

    // MARK: Output

    @Test func linesArriveInOrderAndTheExitIsLast() async throws {
        let events = try await run(script: "printf 'a\\nb\\n'; exit 3")
        #expect(events == [.line(Data("a".utf8)), .line(Data("b".utf8)),
                           .exited(AgentExit(status: 3, signal: nil, reason: .endOfStream, stderrTail: ""))])
    }

    @Test func anOverlongLineIsDroppedAndTheStreamGoesOn() async throws {
        let events = try await run(script: "head -c 5000 /dev/zero | tr '\\0' 'x'; printf '\\nok\\n'", limits: .init(maxLineBytes: 1_024))
        #expect(events.prefix(2) == [.oversizedLine(bytes: 5_000), .line(Data("ok".utf8))])
        #expect(events.count == 3)
    }

    @Test func invalidUTF8PassesThroughUntouched() async throws {
        let events = try await run(script: "printf '\\377\\376\\033[31m\\n'")
        #expect(events == [.line(Data([0xFF, 0xFE, 0x1B, 0x5B, 0x33, 0x31, 0x6D])), Self.exited(0, .endOfStream)])
    }

    @Test func aLastLineWithoutANewlineStillArrives() async throws {
        #expect(try await run(script: "printf 'a\\npartial'") == [Self.line("a"), Self.line("partial"), Self.exited(0, .endOfStream)])
    }

    @Test func aSlowReaderPushesBackInsteadOfBuffering() async throws {
        let running = try RunningScript("seq 1 10000", limits: .init(maxQueuedLines: 2))
        #expect(try await Self.eventually { running.transport.queuedLines == 2 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(running.transport.queuedLines == 2)
        let events = await running.rest()
        #expect(events.count == 10_001)
        #expect(events.dropLast() == (1...10_000).map { Self.line(String($0)) })
        #expect(events.last == Self.exited(0, .endOfStream))
    }

    @Test func aStalledReaderStopsTheAgentAtThePipe() async throws {
        // 100 000 lines are about 590 KiB: more than the reader's chunk and the pipe hold together.
        let running = try RunningScript("seq 1 100000; echo done >&2", limits: .init(maxQueuedLines: 4))
        #expect(try await Self.eventually { running.transport.queuedLines == 4 })
        try await Task.sleep(for: .milliseconds(400))
        let identity = try #require(await running.transport.identity())
        #expect(kill(identity.pid, 0) == 0)
        #expect(running.transport.queuedLines == 4)
        let events = await running.rest()
        #expect(events.count == 100_001)
        #expect(events.last == Self.exited(0, .endOfStream, stderr: "done\n"))
    }

    @Test func aCancelledReaderLetsTheAgentRunOnAndStopStillAnswers() async throws {
        let sandbox = try ScriptSandbox()
        let transport = SubprocessTransport(try sandbox.spec("seq 1 100000; exit 4"), limits: .init(maxQueuedLines: 2))
        let stream = try transport.start()
        // A reader that takes one event and then stalls, so the queue fills behind it.
        let reader = Task { () -> Int in
            var count = 0
            for await _ in stream {
                count += 1
                try? await Task.sleep(for: .seconds(3_600))
            }
            return count
        }
        #expect(try await Self.eventually { transport.queuedLines == 2 })
        reader.cancel()
        #expect(await reader.value < 100_001)
        let exit = await transport.stop(grace: .seconds(10))
        #expect(exit.status == 4)
        #expect(transport.queuedLines == 0)
    }

    // MARK: Standard error

    @Test func standardErrorOverTheLimitKeepsItsLast16KiB() async throws {
        // 1 000 lines of 21 bytes: the tail is cut inside a line, and that line is left out.
        let events = try await run(script: "i=1000; while [ $i -lt 2000 ]; do echo \"line $i ..........\" >&2; i=$((i+1)); done; exit 1")
        guard case .exited(let exit) = events.last else {
            Issue.record("no exit")
            return
        }
        let lines = exit.stderrTail.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(exit.stderrTail.utf8.count == ((16 << 10) / 21) * 21)
        #expect(lines.first == "line 1220 ..........")
        #expect(lines.dropLast().last == "line 1999 ..........")
        #expect(exit.status == 1)
    }

    @Test func aCutTailNeverStartsInsideALine() async throws {
        // The cut falls inside the key: what is left of it could not be recognised as a secret.
        let secret = "password=" + String(repeating: "hunter2 ", count: 4)
        let events = try await run(
            script: "printf '\(secret)\\nnext line\\n' >&2", limits: .init(stderrTailBytes: 30))
        #expect(events == [Self.exited(0, .endOfStream, stderr: "next line\n")])
        // One line longer than the tail: nothing of it can be trusted to be free of a secret.
        let oneLine = try await run(script: "head -c 20000 /dev/zero | tr '\\0' '.' >&2; printf 'END' >&2")
        #expect(oneLine == [Self.exited(0, .endOfStream, stderr: "")])
        // Exactly the limit is not cut.
        #expect(try await run(script: "printf '12345678' >&2", limits: .init(stderrTailBytes: 8)) == [Self.exited(0, .endOfStream, stderr: "12345678")])
    }

    @Test func standardErrorIsRedactedAndInvalidBytesAreReplaced() async throws {
        let events = try await run(script: "printf 'api_key=sk-ant-abcdef123456 \\377 ok' >&2", limits: .init(stderrTailBytes: 64))
        #expect(events == [Self.exited(0, .endOfStream, stderr: "api_key=[redacted] \u{FFFD} ok")])
    }

    // MARK: Process hygiene

    @Test func theChildLeadsItsOwnGroupAndInheritsNoDescriptors() async throws {
        // Descriptors of the test process without close-on-exec, at numbers the child would
        // not open by itself: none may reach it.
        let low = open("/dev/null", O_RDONLY)
        // Never 255: `/bin/sh` keeps its own script there, so the probe below would find it
        // open. In a full parallel run this process can hold every number from 200 to 254.
        func copy(from minimum: Int32) -> Int32 {
            let first = fcntl(low, F_DUPFD, minimum)
            guard first == 255 else { return first }
            defer { close(first) }
            return fcntl(low, F_DUPFD, 256)
        }
        let leaked = [copy(from: 100), copy(from: 200)]
        defer { ([low] + leaked).forEach { close($0) } }
        #expect(leaked.allSatisfy { $0 >= 100 && fcntl($0, F_GETFD) & FD_CLOEXEC == 0 })
        let running = try RunningScript("read line")
        let transport = running.transport
        let identity = try #require(await transport.identity())
        #expect(identity.pgid == identity.pid); #expect(identity.pgid != getpgrp())
        #expect(getpgid(identity.pid) == identity.pid)
        _ = await transport.stop(grace: .seconds(5))
        // 0, 1, 2 and the two `ls` opens itself (the folder it lists and the one it started
        // in). The plan's brief says 4; macOS's `ls` holds one more.
        #expect(try await lines(of: "ls /dev/fd | wc -l").first == "5")
        let probe = leaked.map { "[ -e /dev/fd/\($0) ] && echo \($0) is open" }.joined(separator: "\n")
        let seen = try await lines(of: probe + "\n[ -e /dev/fd/1 ] && echo checked")
        #expect(seen == ["checked"], "leaked \(leaked)")
    }

    @Test func theChildGetsExactlyTheGivenEnvironmentArgumentsAndFolder() async throws {
        let sandbox = try ScriptSandbox()
        let env = TransportSpec(
            executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: [],
            environment: ["B": "two words", "A": "1", "EMPTY": ""], workingDirectory: sandbox.folder)
        var seen: [TransportEvent] = []
        for await event in try SubprocessTransport(env).start() { seen.append(event) }
        #expect(seen == [Self.line("A=1"), Self.line("B=two words"), Self.line("EMPTY="), Self.exited(0, .endOfStream)])

        let spec = try sandbox.spec("pwd -P; printf '%s|' \"$0\" \"$@\"; echo", arguments: ["a b", "$HOME", "; rm -rf /", ""])
        var output: [String] = []
        for await event in try SubprocessTransport(spec).start() {
            if case .line(let data) = event { output.append(String(decoding: data, as: UTF8.self)) }
        }
        let folder = try #require(realpath(sandbox.folder.path, nil))
        defer { free(folder) }
        #expect(output == [String(cString: folder), spec.executable.path + "|a b|$HOME|; rm -rf /||"])
    }

    @Test func signalsTheAppIgnoresAreDefaultAgainInTheChild() async throws {
        let before = signal(SIGUSR2, SIG_IGN)
        defer { signal(SIGUSR2, before) }
        // The script signals itself: an inherited "ignore" would let it reach the echo.
        let events = try await run(script: "kill -USR2 $$; sleep 1; echo survived")
        #expect(events == [Self.exited(nil, signal: SIGUSR2, .crashed)])
    }

    @Test func identityIsTheKernelsStartTimeAndIsGoneAfterTheExit() async throws {
        let sandbox = try ScriptSandbox()
        let fallback = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = SubprocessTransport(try sandbox.spec("read line"), clock: { fallback })
        #expect(await transport.identity() == nil)
        let before = Date()
        let stream = try transport.start()
        let identity = try #require(await transport.identity())
        #expect(identity.startedAt == Spawn.startTime(of: identity.pid))
        #expect(abs(identity.startedAt.timeIntervalSince(before)) < 60)
        await transport.closeInput()
        for await _ in stream {}
        #expect(await transport.identity() == nil)
        #expect(Spawn.startTime(of: -1) == nil)
    }

    @Test func withoutAKernelStartTimeTheClockIsUsed() async throws {
        let sandbox = try ScriptSandbox()
        let fallback = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = SubprocessTransport(try sandbox.spec("exit 0"), limits: .init(), clock: { fallback }, startTime: { _ in nil }, exitNotice: 500)
        let stream = try transport.start()
        #expect(await transport.identity()?.startedAt == fallback)
        for await _ in stream {}
    }

    // MARK: Start failures

    @Test func aNonExecutablePathThrows() throws {
        let sandbox = try ScriptSandbox()
        let plain = try sandbox.file("plain.sh", "#!/bin/sh\nexit 0\n", mode: 0o600)
        let missing = sandbox.folder.appendingPathComponent("missing")
        for url in [plain, missing, sandbox.folder] {
            let spec = TransportSpec(executable: url, arguments: [], environment: [:], workingDirectory: sandbox.folder)
            #expect(throws: TransportFailure.notExecutable(url.path(percentEncoded: false))) { try SubprocessTransport(spec).start() }
        }
    }

    @Test func aFailedSpawnIsReportedAndLeavesNothingBehind() async throws {
        let sandbox = try ScriptSandbox()
        let base = try sandbox.spec("exit 0")
        let noFolder = TransportSpec(
            executable: base.executable, arguments: [], environment: [:],
            workingDirectory: sandbox.folder.appendingPathComponent("nowhere"))
        let transport = SubprocessTransport(noFolder)
        #expect(throws: TransportFailure.spawnFailed(errno: ENOENT)) { try transport.start() }
        #expect(await transport.identity() == nil)
        #expect(throws: TransportFailure.notRunning) { try transport.start() }
        #expect(await transport.stop(grace: .zero) == AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: ""))

        let garbage = try sandbox.file("garbage", "\u{1}\u{2}not a program", mode: 0o700)
        let notAProgram = TransportSpec(executable: garbage, arguments: [], environment: [:], workingDirectory: sandbox.folder)
        #expect(throws: TransportFailure.spawnFailed(errno: ENOEXEC)) { try SubprocessTransport(notAProgram).start() }
    }

    @Test func stringsTheKernelWouldCutOrMisreadAreRefused() throws {
        let sandbox = try ScriptSandbox()
        let base = try sandbox.spec("exit 0")
        let specs = [
            TransportSpec(executable: base.executable, arguments: ["a\0b"], environment: [:], workingDirectory: sandbox.folder),
            TransportSpec(executable: base.executable, arguments: [], environment: ["A": "x\0y"], workingDirectory: sandbox.folder),
            TransportSpec(executable: base.executable, arguments: [], environment: ["A=B": "x"], workingDirectory: sandbox.folder),
            TransportSpec(executable: base.executable, arguments: [], environment: ["": "x"], workingDirectory: sandbox.folder),
            TransportSpec(
                executable: base.executable, arguments: [], environment: [:],
                workingDirectory: URL(fileURLWithPath: sandbox.folder.path + "\0/etc")),
        ]
        for spec in specs {
            #expect(throws: TransportFailure.spawnFailed(errno: EINVAL)) { try SubprocessTransport(spec).start() }
        }
    }

    @Test func aTransportStartsOnce() async throws {
        let running = try RunningScript("read line")
        #expect(throws: TransportFailure.notRunning) { try running.transport.start() }
        #expect(await running.transport.stop(grace: .seconds(5)).reason == .requested)
    }

    // MARK: Input

    @Test func writesReachStdinAndClosingInputEndsACat() async throws {
        let running = try RunningScript("cat")
        try await running.transport.write(Data("x".utf8))
        #expect(await running.next() == Self.line("x"))
        try await running.transport.write(Data([0xFF, 0x00]))
        #expect(await running.next() == .line(Data([0xFF, 0x00])))
        await running.transport.closeInput()
        #expect(await running.rest() == [Self.exited(0, .endOfStream)])
        await running.transport.closeInput()
    }

    @Test func writeNeedsARunningProcessWithItsInputOpen() async throws {
        let sandbox = try ScriptSandbox()
        let transport = SubprocessTransport(try sandbox.spec("read line; echo got; read more"))
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Data("early".utf8)) }
        var iterator = try transport.start().makeAsyncIterator()
        try await transport.write(Data("x".utf8))
        #expect(await iterator.next() == Self.line("got"))
        await transport.closeInput()
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Data("closed".utf8)) }
        #expect(await iterator.next() == Self.exited(1, .endOfStream))
        #expect(await iterator.next() == nil)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Data("late".utf8)) }
    }

    @Test func aLineOverTheLimitOrHoldingANewlineIsNotWritten() async throws {
        let running = try RunningScript("cat", limits: .init(maxLineBytes: 4))
        await #expect(throws: TransportFailure.lineTooLong(bytes: 5)) { try await running.transport.write(Data("12345".utf8)) }
        await #expect(throws: TransportFailure.writeFailed(errno: EINVAL)) { try await running.transport.write(Data("a\nb".utf8)) }
        try await running.transport.write(Data("1234".utf8))
        await running.transport.closeInput()
        #expect(await running.rest() == [Self.line("1234"), Self.exited(0, .endOfStream)])
    }

    @Test func aWriteToAnAgentThatClosedItsInputFails() async throws {
        let running = try RunningScript("exec <&-; echo closed; sleep 30")
        #expect(await running.next() == Self.line("closed"))
        await #expect(throws: TransportFailure.writeFailed(errno: EPIPE)) { try await running.transport.write(Data("x".utf8)) }
        #expect(await running.transport.stop(grace: .milliseconds(100)).reason == .requested)
    }

    @Test func aWriteThatFindsThePipeClosedByAnExitReportsTheExit() async throws {
        // The agent reads the first byte of a write, closes its stdin, and exits only once the
        // test saw that. So the write is under way before the exit, finds the pipe closed, and
        // waits (here: as long as it takes) to learn which it is.
        let sandbox = try ScriptSandbox()
        let transport = SubprocessTransport(
            try sandbox.spec("head -c 1 >/dev/null; exec <&-; echo closed; \(Self.untilGo); exit 0"), limits: .init(),
            clock: Date.init, startTime: Spawn.startTime(of:), exitNotice: 60_000)
        var iterator = try transport.start().makeAsyncIterator()
        let write = Task { await Self.writeFailure(transport, Self.pipeful) }
        #expect(await iterator.next() == Self.line("closed"))
        try sandbox.go()
        #expect(await write.value == .notRunning)
        #expect(await iterator.next() == Self.exited(0, .endOfStream))
    }

    @Test func aLineLargerThanThePipeWaitsForTheAgentToRead() async throws {
        let running = try RunningScript("sleep 0.5; wc -c")
        try await running.transport.write(Data(repeating: 0x61, count: 1 << 20))
        await running.transport.closeInput()
        #expect(await running.nextLine()?.trimmingCharacters(in: .whitespaces) == String((1 << 20) + 1))
        #expect(await running.rest() == [Self.exited(0, .endOfStream)])
    }

    @Test func aWriteStuckOnAnAgentThatDoesNotReadEndsWhenItIsStopped() async throws {
        let running = try RunningScript("head -c 1 >/dev/null; echo reading; sleep 30")
        let transport = running.transport
        let stuck = Task { await Self.writeFailure(transport, Self.pipeful) }
        // The agent took the first byte, so the write is under way, and nobody reads the rest.
        #expect(await running.next() == Self.line("reading"))
        #expect(await transport.stop(grace: .milliseconds(100)).reason == .requested)
        // The write may see the closed pipe before the exit is known; it still reports the exit.
        #expect(await stuck.value == TransportFailure.notRunning)
    }

    @Test func aWriteStuckOnADescendantThatKeepsTheInputEndsWithTheAgent() async throws {
        // The background job has a group of its own (`set -m`) and the agent's stdin, which it
        // never reads. The pipe stays open after the agent, so only the exit can end the write.
        // The agent exits once the test saw the write under way (its first byte was read).
        let running = try RunningScript(
            Self.jobControl + "sleep 300 <&0 &\necho $!\nhead -c 1 >/dev/null\necho reading\n\(Self.untilGo)\nexit 0")
        let escapee = try #require(await running.nextPid())
        defer { kill(escapee, SIGKILL) }
        let transport = running.transport
        let write = Task { await Self.writeFailure(transport, Self.pipeful) }
        #expect(await running.next() == Self.line("reading"))
        try running.sandbox.go()
        #expect(await write.value == .notRunning)
        let rest = await running.rest()
        #expect(rest == [Self.exited(0, .endOfStream)])
    }

    /// The failure `write` threw, or nil when it succeeded.
    static func writeFailure(_ transport: SubprocessTransport, _ line: Data) async -> TransportFailure? {
        do throws(TransportFailure) {
            try await transport.write(line)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Stop and exit

    @Test func stopKillsTheWholeProcessGroup() async throws {
        // The script starts `sleep 300 &`, prints the child's pid, then waits on stdin.
        let running = try RunningScript("sleep 300 &\necho $!\nread line")
        let childPid = try #require(await running.nextPid())
        #expect(kill(childPid, 0) == 0)
        let exit = await running.transport.stop(grace: .milliseconds(200))
        #expect(exit.reason == .requested)
        #expect(try await Self.isGone(childPid))
        #expect(await running.rest() == [.exited(exit)])
    }

    @Test func anAgentThatIgnoresItsInputIsTerminated() async throws {
        let running = try RunningScript("sleep 300 &\necho $!\nwait")
        let childPid = try #require(await running.nextPid())
        let exit = await running.transport.stop(grace: .milliseconds(100))
        #expect(exit == AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: ""))
        #expect(try await Self.isGone(childPid))
    }

    @Test func anAgentThatIgnoresTerminationIsKilled() async throws {
        let running = try RunningScript("trap '' TERM\necho ready\nwhile :; do sleep 1; done")
        #expect(await running.next() == Self.line("ready"))
        let identity = try #require(await running.transport.identity())
        let exit = await running.transport.stop(grace: .milliseconds(100))
        #expect(exit == AgentExit(status: nil, signal: SIGKILL, reason: .requested, stderrTail: ""))
        #expect(try await Self.isGone(identity.pid))
        #expect(await running.transport.stop(grace: .zero) == exit)
    }

    @Test func stopOnAnExitedProcessReturnsTheRecordedExit() async throws {
        let running = try RunningScript("echo bye >&2; exit 7")
        let events = await running.rest()
        let recorded = AgentExit(status: 7, signal: nil, reason: .endOfStream, stderrTail: "bye\n")
        #expect(events == [.exited(recorded)])
        #expect(await running.transport.stop(grace: .seconds(5)) == recorded)
    }

    @Test func stopBeforeStartMeansItNeverRuns() async throws {
        let sandbox = try ScriptSandbox()
        let transport = SubprocessTransport(try sandbox.spec("exit 0"))
        #expect(await transport.stop(grace: .zero) == AgentExit(status: nil, signal: nil, reason: .requested, stderrTail: ""))
        #expect(throws: TransportFailure.notRunning) { try transport.start() }
    }

    @Test func aSignalNobodyAskedForIsACrash() async throws {
        #expect(try await run(script: "echo last; kill -9 $$") == [Self.line("last"), Self.exited(nil, signal: SIGKILL, .crashed)])
    }

    @Test func anAgentThatLeftItsGroupIsStillStopped() async throws {
        // The agent puts a child into a group of its own and joins it. Its old group is then
        // empty, so only a signal to the process itself can reach it.
        let perl = "my $c = fork(); if ($c == 0) { sleep 300; exit 0 } setpgrp($c, $c); setpgrp(0, $c); $| = 1; print \"$c\\n\"; sleep 300"
        let running = try RunningScript("exec /usr/bin/perl -e '\(perl)'")
        let child = try #require(await running.nextPid())
        defer { kill(child, SIGKILL) }
        let identity = try #require(await running.transport.identity())
        #expect(getpgid(identity.pid) == child)
        let exit = await running.transport.stop(grace: .milliseconds(100))
        #expect(exit == AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: ""))
        #expect(await running.rest() == [.exited(exit)])
    }

    @Test func aStreamDroppedUnreadFreesTheTransportOnceTheAgentIsGone() async throws {
        let sandbox = try ScriptSandbox()
        weak var released: SubprocessTransport?
        let pid: Int32
        do {
            let transport = SubprocessTransport(try sandbox.spec("seq 1 100000; echo over >&2"), limits: .init(maxQueuedLines: 2))
            released = transport
            let stream = try transport.start()
            pid = try #require(await transport.identity()).pid
            // The reader is blocked on the full queue; nobody ever reads the stream.
            #expect(try await Self.eventually { transport.queuedLines == 2 })
            _ = stream
        }
        // With the stream gone the output is dropped, the agent finishes, and the threads that
        // held the transport and its descriptors end.
        #expect(try await Self.isGone(pid))
        #expect(try await Self.eventually { released == nil })
    }

    @Test func aStreamDroppedUnreadDoesNotHoldStopBack() async throws {
        let sandbox = try ScriptSandbox()
        let transport = SubprocessTransport(try sandbox.spec("seq 1 100000; exit 6"), limits: .init(maxQueuedLines: 2))
        do {
            let stream = try transport.start()
            #expect(try await Self.eventually { transport.queuedLines == 2 })
            _ = stream
        }
        #expect(await transport.stop(grace: .seconds(10)).status == 6)
        #expect(transport.queuedLines == 0)
    }

    @Test func whenTheAgentExitsWhatIsLeftOfItsGroupIsKilled() async throws {
        let running = try RunningScript("sleep 300 &\necho $!\nexit 0")
        let childPid = try #require(await running.nextPid())
        #expect(await running.rest() == [Self.exited(0, .endOfStream)])
        #expect(try await Self.isGone(childPid))
    }

    @Test func aDescendantOutsideTheGroupCannotHoldTheStreamOpen() async throws {
        // `set -m` gives the background job a group of its own, so the group kill misses it
        // and it keeps the agent's stdout open.
        let running = try RunningScript(Self.jobControl + "sleep 300 &\necho $!\nexit 0")
        let escapee = try #require(await running.nextPid())
        defer { kill(escapee, SIGKILL) }
        let rest = await running.rest()
        #expect(rest == [Self.exited(0, .endOfStream)])
        #expect(kill(escapee, 0) == 0)
    }

    @Test func aDescendantThatKeepsWritingIsCutOff() async throws {
        let running = try RunningScript(Self.jobControl + "yes &\necho $!\nexit 0")
        var escapee: Int32?
        var exits = 0
        while let event = await running.next() {
            if case .line(let data) = event, escapee == nil, let pid = Int32(String(decoding: data, as: UTF8.self)) { escapee = pid }
            if case .exited = event { exits += 1 }
        }
        #expect(exits == 1)
        // Its stdout is closed now, so the next write ends it.
        #expect(try await Self.isGone(try #require(escapee)))
    }
}

/// F2: the system calls under the transport, each failure path on its own.
struct SubprocessTransportSpawnTests {
    @Test func aFailedCallBecomesASpawnFailure() throws {
        try Spawn.check(0)
        #expect(throws: TransportFailure.spawnFailed(errno: EMFILE)) { try Spawn.check(EMFILE) }
        errno = ENFILE
        #expect(throws: TransportFailure.spawnFailed(errno: ENFILE)) { try Spawn.checkErrno(-1) }
        try Spawn.checkErrno(0)
    }

    @Test func aCallInterruptedByASignalIsRepeated() {
        var calls = 0
        let result = Spawn.retrying {
            calls += 1
            errno = calls < 3 ? EINTR : EIO
            return calls < 3 ? -1 : 42
        }
        #expect(result == 42)
        #expect(calls == 3)
        #expect(Spawn.retrying { errno = EIO; return -1 } == -1)
    }

    @Test func aProcessThatIsNotOursCannotBeAwaitedOrCollected() {
        // pid 1 is never a child of the tests.
        #expect(!Spawn.awaitExit(1))
        #expect(Spawn.reap(1) == nil)
    }

    @Test func theExitSignalIsReadableOnlyOnceItsOtherEndIsClosed() throws {
        var opened: [Int32] = []
        let signal = try Spawn.pipe(&opened)
        defer { close(signal.read) }
        #expect(opened == [signal.read, signal.write])
        #expect(opened.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 })
        #expect(!Spawn.isReadable(signal.read, withinMilliseconds: 20))
        close(signal.write)
        #expect(Spawn.isReadable(signal.read, withinMilliseconds: 20))
    }

    @Test func aDescriptorThatCannotBePreparedFailsTheStart() {
        #expect(throws: TransportFailure.spawnFailed(errno: EBADF)) { try Spawn.prepareForWriting(-1) }
    }

    @Test func aCutTailLosesItsFirstLine() {
        #expect(SubprocessTransport.stderrTail(Data("abc\ndef\n".utf8), cut: false) == "abc\ndef\n")
        #expect(SubprocessTransport.stderrTail(Data("abc\ndef\n".utf8), cut: true) == "def\n")
        #expect(SubprocessTransport.stderrTail(Data("abc".utf8), cut: true) == "")
        #expect(SubprocessTransport.stderrTail(Data("\ntoken=abcdef\n".utf8), cut: true) == "token=[redacted]\n")
    }

    @Test func aWaitStatusBecomesAnExit() {
        #expect(SubprocessTransport.exit(waitStatus: 0, requested: false, stderrTail: "t") == AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "t"))
        #expect(SubprocessTransport.exit(waitStatus: 3 << 8, requested: false, stderrTail: "") == AgentExit(status: 3, signal: nil, reason: .endOfStream, stderrTail: ""))
        #expect(SubprocessTransport.exit(waitStatus: 255 << 8, requested: true, stderrTail: "") == AgentExit(status: 255, signal: nil, reason: .requested, stderrTail: ""))
        #expect(SubprocessTransport.exit(waitStatus: SIGSEGV, requested: false, stderrTail: "") == AgentExit(status: nil, signal: SIGSEGV, reason: .crashed, stderrTail: ""))
        // A core dump sets the high bit of the low byte.
        #expect(SubprocessTransport.exit(waitStatus: SIGABRT | 0x80, requested: false, stderrTail: "") == AgentExit(status: nil, signal: SIGABRT, reason: .crashed, stderrTail: ""))
        #expect(SubprocessTransport.exit(waitStatus: SIGTERM, requested: true, stderrTail: "") == AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: ""))
        // Nobody could collect it: how it ended is unknown.
        #expect(SubprocessTransport.exit(waitStatus: nil, requested: false, stderrTail: "") == AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: ""))
    }

    @Test func theLimitsAreTheSpecs() {
        let limits = SubprocessTransport.Limits()
        #expect(limits.maxLineBytes == 8 << 20)
        #expect(limits.maxQueuedLines == 1_024)
        #expect(limits.maxQueuedBytes == 32 << 20)
        #expect(limits.stderrTailBytes == 16 << 10)
        #expect(limits == .init(maxLineBytes: 8_388_608, maxQueuedLines: 1_024, maxQueuedBytes: 33_554_432, stderrTailBytes: 16_384))
    }
}
