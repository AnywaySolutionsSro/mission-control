import Foundation
import MCProtocol

/// Codex's plan limits, read passively from the newest rollout's last `token_count` event
/// (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`). Only the rollouts are read, never
/// Codex's login; the walk and the read are bounded, and every value is validated.
struct CodexLimitsReader: Sendable {
    /// Day folders looked at, newest first: a session started days ago may still write.
    static let maxDayFolders = 4
    static let maxFilesPerFolder = 512
    /// Only this much of the end of the file is read.
    static let tailBytes = 256 * 1_024

    let sessionsRoot: URL

    init(home: String) {
        sessionsRoot = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".codex/sessions", isDirectory: true)
    }

    func read() -> CodexLimits? {
        guard let file = newestRollout(), let tail = Self.tail(of: file) else { return nil }
        return Self.limits(rolloutTail: tail)
    }

    func newestRollout() -> URL? {
        let manager = FileManager.default
        var candidates: [(url: URL, modified: Date)] = []
        for folder in dayFolders() {
            let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }
                .prefix(Self.maxFilesPerFolder)
            for name in names {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                // Never follow a link out of the folder.
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true, let modified = values.contentModificationDate
                else { continue }
                candidates.append((url, modified))
            }
        }
        return candidates.max { $0.modified < $1.modified }?.url
    }

    /// The newest `YYYY/MM/DD` folders, newest first.
    func dayFolders() -> [URL] {
        var days: [URL] = []
        for year in Self.numbered(sessionsRoot, digits: 4) {
            for month in Self.numbered(year, digits: 2) {
                for day in Self.numbered(month, digits: 2) {
                    days.append(day)
                    if days.count == Self.maxDayFolders { return days }
                }
            }
        }
        return days
    }

    /// Subfolders named by `digits` digits, newest (largest) first.
    static func numbered(_ folder: URL, digits: Int) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names
            .filter { $0.count == digits && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
            .sorted(by: >)
            .map { folder.appendingPathComponent($0, isDirectory: true) }
    }

    static func tail(of file: URL) -> String? {
        // One guard: a file that cannot be opened, measured or read is simply skipped.
        guard let handle = try? FileHandle(forReadingFrom: file),
              let end = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: end > UInt64(tailBytes) ? end - UInt64(tailBytes) : 0)) != nil,
              let data = try? handle.readToEnd()
        else { return nil }
        try? handle.close()
        return String(decoding: data, as: UTF8.self)
    }

    /// The last `token_count` line in `tail` with readable limits.
    static func limits(rolloutTail tail: String) -> CodexLimits? {
        for line in tail.split(whereSeparator: \.isNewline).reversed()
        where line.contains("\"token_count\"") && line.contains("\"rate_limits\"") {
            guard let record = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                  let limits = limits(record: record)
            else { continue }
            return limits
        }
        return nil
    }

    static func limits(record: JSONValue) -> CodexLimits? {
        guard let payload = record["payload"], payload["type"]?.stringValue == "token_count",
              let rateLimits = payload["rate_limits"],
              let observedAt = record["timestamp"]?.stringValue.flatMap(date)
        else { return nil }
        let primary = window(rateLimits["primary"], observedAt: observedAt)
        let secondary = window(rateLimits["secondary"], observedAt: observedAt)
        guard primary != nil || secondary != nil else { return nil }
        return CodexLimits(primary: primary, secondary: secondary, planType: rateLimits["plan_type"]?.stringValue)
    }

    /// `{used_percent, window_minutes, resets_at (epoch s) | resets_in_seconds}`.
    static func window(_ value: JSONValue?, observedAt: Date) -> UsageWindow? {
        guard case .number(let used)? = value?["used_percent"] else { return nil }
        let resetsAt: Date?
        if case .number(let epoch)? = value?["resets_at"], epoch.isFinite, (1_000_000_000...100_000_000_000).contains(epoch) {
            resetsAt = Date(timeIntervalSince1970: epoch)
        } else if case .number(let seconds)? = value?["resets_in_seconds"], seconds.isFinite, (0...31_622_400).contains(seconds) {
            resetsAt = observedAt.addingTimeInterval(seconds)
        } else {
            resetsAt = nil
        }
        var minutes: Int?
        if case .number(let raw)? = value?["window_minutes"], raw.isFinite, (1...1_000_000).contains(raw) {
            minutes = Int(raw)
        }
        return UsageWindow(usedPercent: used, resetsAt: resetsAt, windowMinutes: minutes, observedAt: observedAt)
    }

    static func date(_ text: String) -> Date? {
        guard text.utf8.count <= 64 else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
