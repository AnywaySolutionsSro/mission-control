import Foundation
import MCHost
import Testing
@testable import MCUI

/// Whether the host runs the supervisor's initiative checks: the windowed app does; a
/// `--host-only` run does unless `MC_INITIATIVE=off` (e2e); tests never.
@MainActor
@Suite(.serialized)
struct LaunchInitiativeTests {
    let program = "/Applications/Octopod.app/Contents/MacOS/Octopod"

    @Test func hostOnlyReadsTheInitiativeSwitch() throws {
        let off = try LaunchOptions.parse(arguments: [program, "--host-only"], environment: ["MC_INITIATIVE": "off"])
        #expect(!off.runsInitiative)
        let on = try LaunchOptions.parse(arguments: [program, "--host-only"], environment: ["MC_INITIATIVE": "on"])
        #expect(on.runsInitiative)
        #expect(try LaunchOptions.parse(arguments: [program, "--host-only"], environment: [:]).runsInitiative)
        for bad in ["", "OFF", "0", "off "] {
            #expect(throws: LaunchOptionsError.invalidInitiative) {
                try LaunchOptions.parse(arguments: [program, "--host-only"], environment: ["MC_INITIATIVE": bad])
            }
        }
        #expect(LaunchOptionsError.invalidInitiative.message == "MC_INITIATIVE must be on or off")
    }

    @Test func theWindowedAppIgnoresTheSwitchAndRunsTheChecks() throws {
        let options = try LaunchOptions.parse(arguments: [program], environment: ["MC_INITIATIVE": "off"])
        #expect(options.runsInitiative)
        #expect(options.ignoredVariables == ["MC_INITIATIVE"])
    }

    @Test func theStandardRuntimeRunsTheChecksAndOthersDoNot() throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        #expect(HostRuntime.standard(paths: root.paths, hookBinary: nil, loginItem: nil).runsInitiative)
        #expect(!makeRuntime(root).runsInitiative)
    }

    @Test func aRuntimeWithTheChecksMakesTheirPrivateFolderAndStopsThem() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let runtime = HostRuntime(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: NoTmuxRunner(), http: NoHTTP(),
            loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions(), runsInitiative: true)
        try await runtime.start()
        let folder = root.paths.root.appendingPathComponent(HostRuntime.initiativeFolder)
        #expect(root.mode(folder) == 0o700)
        runtime.stop()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [".octopod-initiative"])
    }
}
