import Foundation
import MCProtocol
import Testing
@testable import MCHost

enum HealthFixtures {
    static let vmStat = """
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Pages free:                                  2166232.
        a line without a colon
        Pages active:                                2759555.
        Pages wired down:                             305059.
        Pages purgeable:                               15297.
        "Translation faults":                     5499649514.
        Anonymous pages:                             3395158.
        Pages occupied by compressor:                   4255.
        """

    static let sysctl = """
        hw.memsize: 137438953472
        hw.ncpu: 18
        kern.boottime: { sec = 1794667442, usec = 235382 } Sat Nov 14 15:44:02 2026
        kern.memorystatus_vm_pressure_level: 2
        """

    /// launchd, a tmux pane (100) with claude (101) and its child (102), an unrelated process.
    static let ps = """
            1     0   2.2  41520 13-21:03:13
          100     1   0.5   2048 1-02:00:00
          101   100  80.0 524288    05:10
          102   101  40.0 262144    00:07
          200     1  10.0   1024    01:00:00
        """
}

struct HealthParserTests {
    @Test func vmStatCountsAppWiredAndCompressedMemory() {
        let pages: UInt64 = (3_395_158 - 15_297) + 305_059 + 4_255
        #expect(HealthParsers.memoryUsed(vmStat: HealthFixtures.vmStat) == pages * 16_384)
    }

    @Test(arguments: [
        "",
        "Pages free: 1.",
        // No page size.
        "Anonymous pages: 1.\nPages wired down: 1.\nPages occupied by compressor: 1.",
        // An absurd page size.
        "Mach Virtual Memory Statistics: (page size of 99999999999 bytes)\nAnonymous pages: 1.\nPages wired down: 1.\nPages occupied by compressor: 1.",
        // Counts that overflow.
        "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nAnonymous pages: 18446744073709551615.\nPages wired down: 18446744073709551615.\nPages occupied by compressor: 1.",
        "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nAnonymous pages: 18446744073709551614.\nPages wired down: 0.\nPages occupied by compressor: 1.",
        "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nAnonymous pages: 18446744073709551615.\nPages wired down: 0.\nPages occupied by compressor: 1.",
        "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nAnonymous pages: 1125899906842624.\nPages wired down: 0.\nPages occupied by compressor: 0.",
        // Hostile values.
        "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nAnonymous pages: -5.\nPages wired down: x.\nPages occupied by compressor: 1.",
    ])
    func vmStatWithoutUsableCountsIsNil(_ text: String) {
        #expect(HealthParsers.memoryUsed(vmStat: text) == nil)
    }

    @Test func purgeableNeverExceedsAnonymous() {
        let text = "Mach Virtual Memory Statistics: (page size of 4096 bytes)\nAnonymous pages: 10\nPages purgeable: 50.\nPages wired down: 1.\nPages occupied by compressor: 1."
        #expect(HealthParsers.memoryUsed(vmStat: text) == 2 * 4_096)
    }

    @Test func sysctlReadsEachName() {
        let info = HealthParsers.systemInfo(sysctl: HealthFixtures.sysctl)
        #expect(info == HealthParsers.SystemInfo(memoryBytes: 137_438_953_472, cpuCount: 18, bootTime: 1_794_667_442, pressureLevel: 2))
    }

    @Test func hostileSysctlLeavesValuesOut() {
        let text = """
            hw.memsize: lots
            hw.ncpu: 0
            kern.boottime: { usec = 1 }
            other: 1
            no colon here
            kern.memorystatus_vm_pressure_level: x
            """
        #expect(HealthParsers.systemInfo(sysctl: text) == HealthParsers.SystemInfo())
        #expect(HealthParsers.systemInfo(sysctl: "kern.boottime: { sec = -3 }").bootTime == nil)
        #expect(HealthParsers.systemInfo(sysctl: "kern.boottime: { sec }").bootTime == nil)
    }

    @Test func psRowsParseAndJunkIsSkipped() {
        let rows = HealthParsers.processes(ps: HealthFixtures.ps + "\njunk\n  -1 0 1 1 00:01\n 5 5 nan 1\n 6 1 1 99999999999999\n 7 1 1e9 1\n 8 1 1 1")
        #expect(rows.count == 6)
        #expect(rows[2] == HealthParsers.ProcessRow(pid: 101, ppid: 100, cpuPercent: 80, rssKiB: 524_288, elapsedSeconds: 310))
        #expect(rows[0].elapsedSeconds == 1_198_993)
        #expect(rows.last?.elapsedSeconds == nil)
    }

    @Test(arguments: [
        ("05:10", 310.0), ("01:00:00", 3_600.0), ("2-00:00:01", 172_801.0),
    ])
    func elapsedParses(_ text: String, _ seconds: Double) {
        #expect(HealthParsers.elapsedSeconds(Substring(text)) == seconds)
    }

    @Test(arguments: ["", "5", "1-2-3:00", "x-01:00", "a:b", "1:2:3:4", "-01:00", "999999:00"])
    func badElapsedIsNil(_ text: String) {
        #expect(HealthParsers.elapsedSeconds(Substring(text)) == nil)
    }

    @Test func tmuxPanesGroupBySession() {
        let panes = HealthParsers.panes(tmux: "mc-a 100\nmc-a 300\nmc-b 400\nbad\nmc-c 0\nmc-d x\nmc e 5")
        #expect(panes == ["mc-a": [100, 300], "mc-b": [400]])
    }

    @Test func linesAreBoundedInCountAndLength() {
        let long = String(repeating: "é", count: HealthParsers.maxLineBytes)
        let lines = HealthParsers.lines(long + "\nshort")
        #expect(lines[0].utf8.count <= HealthParsers.maxLineBytes)
        #expect(lines[1] == "short")
        let many = Array(repeating: "x", count: HealthParsers.maxLines + 10).joined(separator: "\n")
        #expect(HealthParsers.lines(many).count == HealthParsers.maxLines)
    }

    @Test func treeAddsUpEachSessionOnce() throws {
        let tree = ProcessLoadTree(HealthParsers.processes(ps: HealthFixtures.ps))
        let load = try #require(tree.load(roots: [100, 100], sessionId: "s-1", name: "mc-a"))
        #expect(load.cpuPercent == 120.5)
        #expect(load.rssBytes == (2_048 + 524_288 + 262_144) * 1_024)
        #expect(load.processCount == 3)
        #expect(load.elapsedSeconds == 93_600)
        #expect(tree.load(roots: [999], sessionId: "s-2", name: "gone") == nil)
        #expect(abs(tree.overallCPU(cores: 18) - 132.7 / 18) < 1e-9)
        #expect(tree.overallCPU(cores: 0) == 100)
    }

    @Test func treeSurvivesCyclesDuplicatesAndHugeTrees() throws {
        let cyclic = [
            HealthParsers.ProcessRow(pid: 10, ppid: 11, cpuPercent: 1, rssKiB: 1, elapsedSeconds: nil),
            HealthParsers.ProcessRow(pid: 11, ppid: 10, cpuPercent: 1, rssKiB: 1, elapsedSeconds: nil),
            HealthParsers.ProcessRow(pid: 11, ppid: 1, cpuPercent: 9, rssKiB: 9, elapsedSeconds: nil),
            HealthParsers.ProcessRow(pid: 12, ppid: 12, cpuPercent: 1, rssKiB: 1, elapsedSeconds: nil),
        ]
        let load = try #require(ProcessLoadTree(cyclic).load(roots: [10, 12], sessionId: "s", name: "n"))
        #expect(load.processCount == 3)
        let wide = (1...5_000).map { HealthParsers.ProcessRow(pid: Int32($0 + 1), ppid: 1, cpuPercent: 0, rssKiB: 1, elapsedSeconds: nil) }
            + [HealthParsers.ProcessRow(pid: 1, ppid: 0, cpuPercent: 0, rssKiB: 1, elapsedSeconds: nil)]
        let big = try #require(ProcessLoadTree(wide).load(roots: [1], sessionId: "s", name: "n"))
        #expect(big.processCount == ProcessLoadTree.maxProcessesPerSession)
    }
}
