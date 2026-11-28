import Foundation
import MCProtocol

/// Parsers for the text the health probes read (`vm_stat`, `sysctl`, `ps`, `tmux`).
/// Each takes untrusted text, reads at most `maxLines` lines, skips what it does not
/// understand and never fails: a value it cannot read is simply absent.
enum HealthParsers {
    static let maxLines = 20_000
    static let maxLineBytes = 512
    /// 1 PiB: a larger resident size is not real.
    static let maxRSSKiB: UInt64 = 1 << 40

    /// Bounded lines: at most `maxLines`, each cut to `maxLineBytes` UTF-8 bytes.
    static func lines(_ text: String) -> [Substring] {
        text.split(whereSeparator: \.isNewline).prefix(maxLines).map { line in
            line.utf8.count <= maxLineBytes ? line : Substring(String(decoding: line.utf8.prefix(maxLineBytes), as: UTF8.self))
        }
    }

    // MARK: vm_stat

    /// Memory in use the way Activity Monitor counts it: app memory (anonymous pages less
    /// purgeable ones), wired memory and the compressor. Nil without the page size or one
    /// of the counts it needs.
    static func memoryUsed(vmStat text: String) -> UInt64? {
        var pageSize: UInt64?
        var counts: [String: UInt64] = [:]
        for line in lines(text) {
            if line.hasPrefix("Mach Virtual Memory Statistics") {
                pageSize = line.split(separator: " ").compactMap { UInt64($0) }.first
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            counts[key] = UInt64(value.hasSuffix(".") ? String(value.dropLast()) : value)
        }
        guard let pageSize, (1...(1 << 20)).contains(pageSize),
              let anonymous = counts["Anonymous pages"],
              let wired = counts["Pages wired down"],
              let compressed = counts["Pages occupied by compressor"]
        else { return nil }
        let purgeable = min(counts["Pages purgeable"] ?? 0, anonymous)
        let pages = (anonymous - purgeable).addingReportingOverflow(wired)
        let total = pages.partialValue.addingReportingOverflow(compressed)
        let bytes = total.partialValue.multipliedReportingOverflow(by: pageSize)
        guard !pages.overflow, !total.overflow, !bytes.overflow else { return nil }
        return bytes.partialValue
    }

    // MARK: sysctl

    struct SystemInfo: Equatable {
        var memoryBytes: UInt64?
        var cpuCount: Int?
        var bootTime: Double?
        var pressureLevel: Int?
    }

    /// `sysctl hw.memsize hw.ncpu kern.boottime kern.memorystatus_vm_pressure_level`
    /// (`name: value` lines; `kern.boottime` is `{ sec = …, usec = … } date`).
    static func systemInfo(sysctl text: String) -> SystemInfo {
        var info = SystemInfo()
        for line in lines(text) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon]
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "hw.memsize": info.memoryBytes = UInt64(value)
            case "hw.ncpu": info.cpuCount = Int(value).flatMap { (1...4_096).contains($0) ? $0 : nil }
            case "kern.boottime": info.bootTime = bootSeconds(value)
            case "kern.memorystatus_vm_pressure_level": info.pressureLevel = Int(value)
            default: continue
            }
        }
        return info
    }

    private static func bootSeconds(_ value: String) -> Double? {
        let parts = value.split(whereSeparator: { " ,{}=".contains($0) })
        guard let index = parts.firstIndex(of: "sec"), parts.indices.contains(index + 1),
              let seconds = Double(parts[index + 1]), seconds > 0
        else { return nil }
        return seconds
    }

    // MARK: ps

    struct ProcessRow: Equatable {
        let pid: Int32
        let ppid: Int32
        let cpuPercent: Double
        let rssKiB: UInt64
        let elapsedSeconds: Double?
    }

    /// `ps -axo pid=,ppid=,pcpu=,rss=,etime=`. Rows that do not parse are skipped.
    static func processes(ps text: String) -> [ProcessRow] {
        lines(text).compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 4, let pid = Int32(fields[0]), pid >= 0, let ppid = Int32(fields[1]), ppid >= 0,
                  let cpu = Double(fields[2]), cpu.isFinite, (0...HealthBounds.maxProcessCPU).contains(cpu),
                  let rss = UInt64(fields[3]), rss <= maxRSSKiB
            else { return nil }
            let elapsed = fields.count > 4 ? elapsedSeconds(fields[4]) : nil
            return ProcessRow(pid: pid, ppid: ppid, cpuPercent: cpu, rssKiB: rss, elapsedSeconds: elapsed)
        }
    }

    /// `ps`'s `etime`: `[[dd-]hh:]mm:ss`.
    static func elapsedSeconds(_ text: Substring) -> Double? {
        let dayParts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(dayParts.count) else { return nil }
        let days = dayParts.count == 2 ? Int(dayParts[0]) : 0
        let clock = dayParts[dayParts.count - 1].split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard let days, (2...3).contains(clock.count), clock.allSatisfy({ $0.map { (0..<100_000).contains($0) } ?? false })
        else { return nil }
        let units = clock.compactMap { $0 }
        let seconds = units.reduce(0) { $0 * 60 + $1 }
        return Double(days) * 86_400 + Double(seconds)
    }

    // MARK: tmux

    /// `tmux list-panes -a -F '#{session_name} #{pane_pid}'`: each session's pane processes.
    static func panes(tmux text: String) -> [String: [Int32]] {
        var panes: [String: [Int32]] = [:]
        for line in lines(text) {
            let fields = line.split(separator: " ")
            guard fields.count == 2, let pid = Int32(fields[1]), pid > 0 else { continue }
            panes[String(fields[0]), default: []].append(pid)
        }
        return panes
    }
}
