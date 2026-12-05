import Foundation
import Synchronization
import Testing
@testable import MCHost

@Test(.realProcesses) func runCapturesStdoutAndPassesArgsLiterally() async throws {
    let result = try await SystemProcessRunner().run(
        URL(fileURLWithPath: "/bin/echo"), ["a;b", "$(id)", "-n"], stdin: nil
    )
    #expect(result.status == 0)
    #expect(String(decoding: result.stdout, as: UTF8.self) == "a;b $(id) -n\n")
    #expect(result.stderr.isEmpty)
}

/// Z3 M-5: a runner given an environment runs its processes in that one only.
@Test(.realProcesses) func aGivenEnvironmentReplacesTheOwnOne() async throws {
    let scrubbed = AgentEnvironment.scrubbed(["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "sk-placeholder", "LANG": "C"], path: nil)
    let result = try await SystemProcessRunner(environment: scrubbed).run(URL(fileURLWithPath: "/usr/bin/env"), [], stdin: nil)
    let lines = Set(String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init))
    #expect(lines.contains("LANG=C") && lines.contains("PATH=/usr/bin:/bin"))
    #expect(!lines.contains { $0.hasPrefix("ANTHROPIC") || $0.hasPrefix("HOME=") })
}

@Test(.realProcesses) func runFeedsStdin() async throws {
    let result = try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/cat"), [], stdin: Data("hello".utf8))
    #expect(String(decoding: result.stdout, as: UTF8.self) == "hello")
}

@Test(.realProcesses) func runReportsStatusAndStderr() async throws {
    let result = try await SystemProcessRunner().run(
        URL(fileURLWithPath: "/bin/sh"), ["-c", "echo oops >&2; exit 3"], stdin: nil
    )
    #expect(result.status == 3)
    #expect(String(decoding: result.stderr, as: UTF8.self) == "oops\n")
}

@Test(.realProcesses) func runToleratesChildThatIgnoresLargeStdin() async throws {
    let result = try await SystemProcessRunner().run(
        URL(fileURLWithPath: "/usr/bin/true"), [], stdin: Data(repeating: 0x41, count: 4 << 20)
    )
    #expect(result.status == 0)
}

@Test(.realProcesses) func runThrowsWhenExecutableMissing() async {
    await #expect(throws: (any Error).self) {
        try await SystemProcessRunner().run(URL(fileURLWithPath: "/nonexistent/binary"), [], stdin: nil)
    }
}

@Test func processResultInit() {
    let result = ProcessResult(status: 1, stdout: Data([1]), stderr: Data([2]))
    #expect(result == ProcessResult(status: 1, stdout: Data([1]), stderr: Data([2])))
}

/// N1: Foundation aborts the process on a NUL in an argument; the runner refuses first.
@Test(arguments: [
    ("/bin/echo", ["ok", "purge\u{0000} now"]),
    ("/bin/echo", ["\u{0000}"]),
    ("/bin/ec\u{0000}ho", ["ok"]),
])
func runRefusesNULBeforeLaunching(executable: String, args: [String]) async {
    await #expect(throws: ProcessRunnerError.invalidArgument) {
        try await SystemProcessRunner().run(URL(fileURLWithPath: executable), args, stdin: nil)
    }
}

/// GH1: a call that is over keeps nothing open. Before, the supervisor of a finished
/// call still held its process and its three pipes until whatever held the supervisor let
/// go (the queued deadline, a busy thread's pool), so a host that ran many short commands
/// at once ran out of descriptors, and `Process.run` then failed with EBADF.
///
/// Only this runner's pipes are watched (other tests open and close pipes meanwhile): each
/// is a `Pipe` it made, and a pipe that is gone has closed its descriptors. The deadline is
/// an hour, so a run that kept its pipes would keep them far beyond the wait below.
@Test(.realProcesses) func finishedRunsHoldNoPipes() async throws {
    let made = PipeRecorder()
    let runner = SystemProcessRunner(
        timeout: .seconds(3_600), killGrace: SystemProcessRunner.defaultKillGrace,
        outputLimit: SystemProcessRunner.defaultOutputLimit, makePipe: made.make)
    let (workers, each) = (32, 40)
    let failures = await withTaskGroup(of: Int.self) { group in
        for _ in 0..<workers {
            group.addTask {
                var failed = 0
                for _ in 0..<each where (try? await runner.run(URL(fileURLWithPath: "/usr/bin/true"), [], stdin: nil))?.status != 0 {
                    failed += 1
                }
                return failed
            }
        }
        return await group.reduce(0, +)
    }
    #expect(failures == 0)
    #expect(made.count == workers * each * 3)
    // A reader thread lets go of its pipe just after the run returns: wait for that, by polls.
    #expect(await eventually { made.alive == 0 }, "\(made.alive) pipes still held")
}

/// The child leaves a grandchild that holds stdout and stderr for a minute. The run returns
/// after its short wait for the pipes, and then the readers must end too: their threads hold
/// the pipes, so a pipe that is gone is a reader that ended. The grandchild is killed after.
@Test(.realProcesses) func aGrandchildHoldingThePipesKeepsNoReaderThread() async throws {
    let made = PipeRecorder()
    let runner = SystemProcessRunner(
        timeout: .seconds(3_600), killGrace: SystemProcessRunner.defaultKillGrace,
        outputLimit: SystemProcessRunner.defaultOutputLimit, makePipe: made.make)
    let result = try await runner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "/bin/sleep 60 & echo $!"], stdin: nil)
    let grandchild = try #require(String(data: result.stdout, encoding: .utf8)
        .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
    #expect(grandchild > 1)
    defer { if grandchild > 1 { kill(grandchild, SIGKILL) } }
    #expect(result.status == 0)
    #expect(await eventually { made.alive == 0 }, "\(made.alive) pipes still held by readers")
}

/// Makes pipes for a runner and remembers each one weakly.
private final class PipeRecorder: Sendable {
    private struct Entry: @unchecked Sendable { weak var pipe: Pipe? }
    private let entries = Mutex<[Entry]>([])

    var make: @Sendable () -> Pipe {
        { [self] in
            let pipe = Pipe()
            entries.withLock { $0.append(Entry(pipe: pipe)) }
            return pipe
        }
    }

    var count: Int { entries.withLock { $0.count } }
    var alive: Int { entries.withLock { $0.filter { $0.pipe != nil }.count } }
}
