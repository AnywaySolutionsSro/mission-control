import Foundation
import Testing
@testable import MCHost

/// Answers by executable path; anything unlisted is "not found". Never runs anything.
private struct CannedRunner: ProcessRunning {
    struct NotFound: Error {}

    let outputs: [String: (Int32, String)]

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        guard let (status, text) = outputs[executable.path] else { throw NotFound() }
        return ProcessResult(status: status, stdout: Data(text.utf8), stderr: Data())
    }
}

private let pmsetOutput = """
    System-wide power settings:
     SleepDisabled\t\t0
    Currently in use:
     standby              1
     Sleep On Power Button 1
     autorestart          0
     womp                 1
     sleep                10 (sleep prevented by powerd)
     displaysleep         10
    """

@Suite struct ReadinessProbeTests {
    @Test func readsEveryCheckWithoutChangingAnything() async {
        let runner = CannedRunner(outputs: [
            "/usr/bin/pmset": (0, pmsetOutput),
            "/bin/launchctl": (0, "\tdisabled services = {\n\t\t\"com.openssh.sshd\" => enabled\n\t}\n"),
            "/opt/homebrew/bin/tailscale": (0, "1.90.4\n  tailscale commit: abc\n"),
            "/usr/bin/defaults": (0, "studio\n"),
            "/usr/bin/fdesetup": (0, "FileVault is On.\n"),
        ])
        let items = await ReadinessProbe(runner: runner).run()
        #expect(items.map(\.id) == ["sleep", "womp", "autorestart", "remoteLogin", "tailscale", "autoLogin", "fileVault"])
        #expect(items.map(\.state) == [.warning, .ok, .warning, .ok, .ok, .ok, .warning])
        #expect(items[0].detail.hasPrefix("Sleeps after 10 min idle."))
        #expect(items[0].fix == "sudo pmset -a sleep 0")
        #expect(items[2].fix == "sudo pmset -a autorestart 1")
        #expect(items[4].detail == "Installed (1.90.4).")
        #expect(items[6].fix == "sudo fdesetup authrestart")
        #expect(items[6].detail.contains("a trade-off, not a fault"))
        #expect(ReadinessProbe.combinedPowerFix(items) == "sudo pmset -a sleep 0 autorestart 1")
    }

    @Test func whatCannotBeReadIsUnknownOrMissing() async {
        let runner = CannedRunner(outputs: ["/usr/bin/pmset": (1, ""), "/usr/bin/defaults": (1, "")])
        let items = await ReadinessProbe(runner: runner).run()
        #expect(items.map(\.state) == [.unknown, .unknown, .unknown, .unknown, .warning, .warning, .unknown])
        #expect(items[4].fix == "brew install --cask tailscale")
        #expect(items[6].fix == nil)
        #expect(ReadinessProbe.combinedPowerFix(items) == "sudo pmset -a sleep 0 womp 1 autorestart 1")
    }

    @Test func aWellSetUpStudioIsAllOK() async {
        let runner = CannedRunner(outputs: [
            "/usr/bin/pmset": (0, " sleep 0\n womp 1\n autorestart 1\n"),
            "/bin/launchctl": (0, "\"com.openssh.sshd\" => false\n"),
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale": (0, ""),
            "/usr/bin/defaults": (0, "me"),
            "/usr/bin/fdesetup": (0, "FileVault is Off.\n"),
        ])
        let items = await ReadinessProbe(runner: runner).run()
        #expect(items.allSatisfy { $0.state == .ok })
        #expect(items[4].detail == "Installed.")
        #expect(items[6].detail.contains("unattended restarts and automatic login need"))
        #expect(items[6].detail.contains("isn't encrypted"))
        #expect(ReadinessProbe.combinedPowerFix(items) == nil)
    }

    @Test func powerSettingsParseDefensively() {
        let values = ReadinessProbe.parsePowerSettings(pmsetOutput + "\n 7 leading number\n no value here\n")
        #expect(values["sleep"] == 10)
        #expect(values["sleep on power button"] == 1)
        #expect(values["sleepdisabled"] == nil)
        #expect(values["no value here"] == nil)
        #expect(ReadinessProbe.parsePowerSettings(" womp 0\n")["womp"] == 0)
    }

    @Test func remoteLoginIsOnOnlyWhenListedAsEnabled() {
        #expect(ReadinessProbe.isRemoteLoginOn("\"com.openssh.sshd\" => enabled"))
        #expect(ReadinessProbe.isRemoteLoginOn("\"com.openssh.sshd\" => false"))
        #expect(!ReadinessProbe.isRemoteLoginOn("\"com.openssh.sshd\" => disabled"))
        #expect(!ReadinessProbe.isRemoteLoginOn("\"com.openssh.sshd\" enabled"))
        #expect(!ReadinessProbe.isRemoteLoginOn("\"com.apple.x\" => enabled"))
    }

    @Test func eachItemWordsItsStates() {
        #expect(ReadinessProbe.wakeItem(0).state == .warning)
        #expect(ReadinessProbe.wakeItem(0).fix == "sudo pmset -a womp 1")
        #expect(ReadinessProbe.autorestartItem(1).state == .ok)
        #expect(ReadinessProbe.remoteLoginItem("").state == .warning)
        #expect(ReadinessProbe.autoLoginItem("  \n").state == .warning)
        #expect(ReadinessProbe.firstLine("") == "")
        #expect(ReadinessProbe.firstLine(String(repeating: "v", count: 60)).count == 40)
    }

    @Test func outputIsBounded() async {
        let big = String(repeating: "x", count: ReadinessProbe.maxOutputBytes + 10)
        let probe = ReadinessProbe(runner: CannedRunner(outputs: ["/x": (0, big)]))
        #expect(await probe.output(URL(fileURLWithPath: "/x"), [])?.utf8.count == ReadinessProbe.maxOutputBytes)
    }

    @Test func itemsCarryWhatTheyAreGiven() {
        let item = ReadinessItem(id: "a", title: "A", state: .ok, detail: "d")
        #expect(item.fix == nil)
        #expect(item.id == "a")
    }
}
