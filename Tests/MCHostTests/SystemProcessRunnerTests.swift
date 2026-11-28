import Foundation
import Testing
@testable import MCHost

@Test func runCapturesStdoutAndPassesArgsLiterally() async throws {
    let result = try await SystemProcessRunner().run(
        URL(fileURLWithPath: "/bin/echo"), ["a;b", "$(id)", "-n"], stdin: nil
    )
    #expect(result.status == 0)
    #expect(String(decoding: result.stdout, as: UTF8.self) == "a;b $(id) -n\n")
    #expect(result.stderr.isEmpty)
}

@Test func runFeedsStdin() async throws {
    let result = try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/cat"), [], stdin: Data("hello".utf8))
    #expect(String(decoding: result.stdout, as: UTF8.self) == "hello")
}

@Test func runReportsStatusAndStderr() async throws {
    let result = try await SystemProcessRunner().run(
        URL(fileURLWithPath: "/bin/sh"), ["-c", "echo oops >&2; exit 3"], stdin: nil
    )
    #expect(result.status == 3)
    #expect(String(decoding: result.stderr, as: UTF8.self) == "oops\n")
}

@Test func runToleratesChildThatIgnoresLargeStdin() async throws {
    let result = try await SystemProcessRunner().run(
        URL(fileURLWithPath: "/usr/bin/true"), [], stdin: Data(repeating: 0x41, count: 4 << 20)
    )
    #expect(result.status == 0)
}

@Test func runThrowsWhenExecutableMissing() async {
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
