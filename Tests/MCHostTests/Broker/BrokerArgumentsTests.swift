import Darwin
import Foundation
import Testing
@testable import MCHost

@Suite struct BrokerArgumentsTests {
    static let id = "6f9619ff-8b86-d011-b42d-00c04fc964ff"

    private func arguments(
        arguments: [String] = ["-p", "--verbose", "--arg", ""], prefixes: [Data] = [Data(#"{"type":"stream_event""#.utf8), Data([0xFF, 0x00])],
        keepAwake: Bool = true, detach: Bool = false
    ) -> BrokerArguments {
        BrokerArguments(
            sessionId: Self.id, dataRoot: URL(fileURLWithPath: "/Users/someone/Library/Application Support/Octopod", isDirectory: true),
            agent: TransportSpec(
                executable: URL(fileURLWithPath: "/opt/homebrew/bin/claude"), arguments: arguments, environment: [:],
                workingDirectory: URL(fileURLWithPath: "/Users/someone/code/demo project", isDirectory: true)),
            ephemeralPrefixes: prefixes, keepAwake: keepAwake, detach: detach)
    }

    private func parse(_ rest: String...) throws(BrokerArgumentError) -> BrokerArguments {
        try BrokerArguments.parse([BrokerArguments.program] + rest)
    }

    /// The options every broker needs.
    private static let required = ["--session", id, "--data-root", "/data", "--agent", "/bin/sh", "--cwd", "/tmp"]

    @Test func argumentsRoundTripAndRefuseAnythingOdd() throws {
        let args = arguments()
        #expect(try BrokerArguments.parse(args.argv(detach: false)) == args)
        #expect(throws: BrokerArgumentError.self) { try BrokerArguments.parse(["octopod-agentd", "--session", "../x"]) }
        // There is no such option: a broker has no network.
        #expect(throws: BrokerArgumentError.unknownOption) { try BrokerArguments.parse(["octopod-agentd", "--listen", "0.0.0.0:1"]) }
    }

    @Test func theArgumentArrayNamesEveryField() throws {
        let args = arguments(arguments: ["-p"], prefixes: [Data("ab".utf8)])
        #expect(args.argv(detach: true) == [
            "octopod-agentd", "--session", Self.id, "--data-root", "/Users/someone/Library/Application Support/Octopod",
            "--agent", "/opt/homebrew/bin/claude", "--cwd", "/Users/someone/code/demo project", "--arg", "-p",
            "--ephemeral", "YWI=", "--keep-awake", "--detach",
        ])
        let plain = arguments(arguments: [], prefixes: [], keepAwake: false)
        #expect(plain.argv(detach: false).count == 9)
        #expect(try BrokerArguments.parse(plain.argv(detach: false)) == plain)
        #expect(try BrokerArguments.parse(args.argv(detach: true)) == arguments(arguments: ["-p"], prefixes: [Data("ab".utf8)], detach: true))
    }

    @Test func theEnvironmentIsNeverInTheArgumentArray() throws {
        let secret = BrokerArguments(
            sessionId: Self.id, dataRoot: URL(fileURLWithPath: "/data"),
            agent: TransportSpec(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: [], environment: ["GITHUB_TOKEN": "ghp_secret"],
                workingDirectory: URL(fileURLWithPath: "/tmp")),
            ephemeralPrefixes: [], keepAwake: false, detach: false)
        #expect(!secret.argv(detach: false).joined(separator: " ").contains("ghp_secret"))
        #expect(secret.agent.environment == ["GITHUB_TOKEN": "ghp_secret"])
        #expect(try BrokerArguments.parse(secret.argv(detach: false)).agent.environment.isEmpty)
    }

    @Test func urlsAreKeptInOneForm() throws {
        let loose = BrokerArguments(
            sessionId: Self.id, dataRoot: URL(fileURLWithPath: "/data/", isDirectory: false),
            agent: TransportSpec(
                executable: URL(fileURLWithPath: "/bin/sh", isDirectory: true), arguments: [], environment: [:],
                workingDirectory: URL(fileURLWithPath: "/tmp", isDirectory: false)),
            ephemeralPrefixes: [], keepAwake: false, detach: false)
        #expect(try BrokerArguments.parse(loose.argv(detach: false)) == loose)
        #expect(loose.dataRoot.path == "/data")
    }

    @Test func everyRequiredOptionMustBeThere() {
        for missing in ["--session", "--data-root", "--agent", "--cwd"] {
            var argv = Self.required
            let index = argv.firstIndex(of: missing)!
            argv.removeSubrange(index...(index + 1))
            #expect(throws: BrokerArgumentError.missing(missing)) { try BrokerArguments.parse(["octopod-agentd"] + argv) }
        }
        #expect(throws: BrokerArgumentError.missing("--session")) { try BrokerArguments.parse([]) }
    }

    @Test func optionsAreGivenOnceAndWithTheirValue() {
        #expect(throws: BrokerArgumentError.duplicate("--session")) { try parse("--session", Self.id, "--session", Self.id) }
        #expect(throws: BrokerArgumentError.duplicate("--keep-awake")) { try parse("--keep-awake", "--keep-awake") }
        #expect(throws: BrokerArgumentError.missingValue("--cwd")) { try parse("--session", Self.id, "--cwd") }
        #expect(throws: BrokerArgumentError.missingValue("--arg")) { try parse("--arg") }
        #expect(throws: BrokerArgumentError.unknownOption) { try parse("stray") }
        #expect(throws: BrokerArgumentError.unknownOption) { try parse("--Session", Self.id) }
    }

    @Test func anArgumentThatLooksLikeAnOptionIsStillAnArgument() throws {
        let parsed = try BrokerArguments.parse(["x"] + Self.required + ["--arg", "--detach", "--arg", "--session"])
        #expect(parsed.agent.arguments == ["--detach", "--session"])
        #expect(!parsed.detach)
        #expect(!parsed.keepAwake)
    }

    @Test func pathsMustBeAbsoluteAndPlain() {
        for bad in ["relative/path", "", "/a/../b", "/a/./b", "/a//b", "/a/", "/a\u{7}b", "/a\nb", "/" + String(repeating: "p", count: 1_024)] {
            for option in ["--data-root", "--agent", "--cwd"] {
                var argv = Self.required
                argv[argv.firstIndex(of: option)! + 1] = bad
                #expect(throws: BrokerArgumentError.invalid(option)) { try BrokerArguments.parse(["octopod-agentd"] + argv) }
            }
        }
        #expect(BrokerArguments.isPath("/"))
        #expect(BrokerArguments.isPath("/Users/someone/a b/ü"))
    }

    @Test func aDataRootWhoseSocketWouldNotFitIsRefusedBeforeAnythingStarts() {
        var argv = Self.required
        argv[3] = "/" + String(repeating: "d", count: 90)
        #expect(throws: BrokerArgumentError.invalid("--data-root")) { try BrokerArguments.parse(["octopod-agentd"] + argv) }
    }

    @Test func theSessionMustBeAUuid() {
        for bad in ["", "../x", "6f9619ff8b86d011b42d00c04fc964ff", Self.id + "/..", "agents"] {
            var argv = Self.required
            argv[1] = bad
            #expect(throws: BrokerArgumentError.invalid("--session")) { try BrokerArguments.parse(["octopod-agentd"] + argv) }
        }
    }

    @Test func agentArgumentsAndPrefixesAreBounded() throws {
        let many = (0...BrokerArguments.maxAgentArguments).flatMap { ["--arg", String($0)] }
        #expect(throws: BrokerArgumentError.invalid("--arg")) { try BrokerArguments.parse(["x"] + Self.required + many) }
        #expect(try BrokerArguments.parse(["x"] + Self.required + Array(many.dropLast(2))).agent.arguments.count == BrokerArguments.maxAgentArguments)
        let long = String(repeating: "a", count: BrokerArguments.maxArgumentBytes + 1)
        #expect(throws: BrokerArgumentError.invalid("--arg")) { try BrokerArguments.parse(["x"] + Self.required + ["--arg", long]) }

        let prefixes = (0...BrokerArguments.maxEphemeralPrefixes).flatMap { _ in ["--ephemeral", "YWI="] }
        #expect(throws: BrokerArgumentError.invalid("--ephemeral")) { try BrokerArguments.parse(["x"] + Self.required + prefixes) }
        for bad in ["", "not base64!", Data(repeating: 1, count: BrokerArguments.maxPrefixBytes + 1).base64EncodedString()] {
            #expect(throws: BrokerArgumentError.invalid("--ephemeral")) { try BrokerArguments.parse(["x"] + Self.required + ["--ephemeral", bad]) }
        }
        let full = Data(repeating: 1, count: BrokerArguments.maxPrefixBytes)
        #expect(try BrokerArguments.parse(["x"] + Self.required + ["--ephemeral", full.base64EncodedString()]).ephemeralPrefixes == [full])
    }
}
