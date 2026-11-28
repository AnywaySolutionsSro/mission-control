import Foundation
import MCProtocol

/// Whether the daily scan may clean the safest leftovers by itself. Off unless the user
/// turns it on in Settings.
public struct HousekeepingConfig: Codable, Sendable, Equatable {
    public var cleansAutomatically: Bool

    public init(cleansAutomatically: Bool = false) {
        self.cleansAutomatically = cleansAutomatically
    }
}

/// What the engine remembers of housekeeping, and where it looks (replaced in tests).
struct HousekeepingState: Sendable {
    var report: HousekeepingReport?
    var lastCleanup: HousekeepingResult?
    /// The user's home folder; empty until the app says where it is: nothing is scanned before.
    var home = ""
    var scratchRoot = "/private/tmp/claude-\(getuid())"
    /// When the next scheduled scan is due; nil while none is scheduled.
    var nextScanAt: Date?
    var trash: @Sendable (URL) -> Bool = LeftoverCleaner.moveToTrash
    /// The longest one scan measures sizes for.
    var scanTime: TimeInterval = 45
}

/// Housekeeping: the host looks for what AI work left on the Studio's disk (once a day and
/// when asked; local, no model, no cost) and removes only what its own rules call safe
/// (`LeftoverScanner`), only when a client's `cleanUpLeftovers` names it (the user's click)
/// or, if the user turned that on, the daily scan's safest class.
extension HostEngine {
    public static let housekeepingInterval: TimeInterval = 86_400
    /// The first scheduled scan waits this long after the host started.
    public static let housekeepingStartDelay: TimeInterval = 600
    static let housekeepingUnavailable = "housekeeping is not available"

    /// Turns housekeeping on for the user's home folder and schedules the daily scan.
    public func configureHousekeeping(home: String) {
        housekeeping.home = home
        housekeeping.nextScanAt = clock().addingTimeInterval(Self.housekeepingStartDelay)
    }

    func handleHousekeeping(_ message: ClientMessage) async -> [ServerMessage] {
        guard !housekeeping.home.isEmpty else { return [.error(Self.housekeepingUnavailable)] }
        guard case .cleanUpLeftovers(let ids) = message else {
            return [.housekeeping(await scanLeftovers().report)]
        }
        let result = await cleanUp(automatic: false) { ids.contains($0.id) }
        return [.housekeepingResult(result), .housekeeping(await scanLeftovers().report)]
    }

    var diskScope: DiskScope {
        DiskScope(
            home: housekeeping.home, projects: [scanProjects()].compactMap { $0 }.flatMap { $0 }.map(\.path), appSupport: paths.root.path,
            scratchRoot: housekeeping.scratchRoot)
    }

    /// Scans now, remembers the report and tells every client.
    @discardableResult
    func scanLeftovers() async -> (report: HousekeepingReport, found: [Leftover]) {
        let scope = diskScope
        let sessions = storedSessions()
        let scanner = LeftoverScanner(
            git: git.reader, scope: scope, liveDirectories: sessions.map(\.projectPath) + sessions.map { checkoutRoot(of: $0).path },
            now: clock(), deadline: Date().addingTimeInterval(housekeeping.scanTime))
        let home = housekeeping.home
        let (found, totals, complete) = await Task.detached {
            let scanned = await scanner.scan(projects: scope.projects)
            let totals = [("Claude transcripts", home + "/.claude/projects"), ("Codex sessions", home + "/.codex/sessions"),
                          ("Mission Control’s own data", scope.appSupport)].map { label, path in
                HousekeepingTotal(label: label, path: path, bytes: DiskMeter.size(of: path, until: scanner.deadline).bytes)
            }
            return (scanned.found, totals, scanned.complete)
        }.value
        let volume = DiskMeter.volume(of: home)
        let report = HousekeepingReport(
            scannedAt: clock(), volumeTotalBytes: volume?.total, volumeFreeBytes: volume?.free,
            items: Array(found.map(\.item).prefix(HousekeepingReport.maxItems)), totals: totals, isComplete: complete,
            lastCleanup: housekeeping.lastCleanup)
        housekeeping.report = report
        broadcast(.housekeeping(report))
        return (report, found)
    }

    /// Scans again and removes the leftovers `wanted` picks, each only if it is safe now.
    func cleanUp(automatic: Bool, _ wanted: @Sendable (HousekeepingItem) -> Bool) async -> HousekeepingResult {
        let cleaner = LeftoverCleaner(git: git.writer, trash: housekeeping.trash)
        var freed: Int64 = 0
        var cleaned: [String] = []
        var failed: [String] = []
        for leftover in await scanLeftovers().found where wanted(leftover.item) {
            if let problem = await cleaner.remove(leftover) {
                failed.append(leftover.item.path + ": " + problem)
            } else {
                freed += leftover.item.bytes
                cleaned.append(leftover.item.path)
            }
        }
        let result = HousekeepingResult(at: clock(), automatic: automatic, freedBytes: freed, cleaned: cleaned, failed: failed)
        housekeeping.lastCleanup = result
        log("host: housekeeping removed \(cleaned.count) leftovers (\(HousekeepingFormat.bytes(freed))), left \(failed.count)")
        return result
    }

    /// The daily scan; with the user's switch on it also removes the safest class.
    func housekeepIfDue() async {
        guard let due = housekeeping.nextScanAt, clock() >= due else { return }
        housekeeping.nextScanAt = clock().addingTimeInterval(Self.housekeepingInterval)
        guard config.housekeeping?.cleansAutomatically == true else {
            await scanLeftovers()
            return
        }
        let result = await cleanUp(automatic: true) { $0.isAutomatic }
        await scanLeftovers()
        if !result.cleaned.isEmpty { broadcast(.housekeepingResult(result)) }
    }

    // MARK: - What the supervisor's tools read

    public func supervisorLeftovers() async -> HousekeepingReport? {
        housekeeping.home.isEmpty ? nil : await scanLeftovers().report
    }

    /// Names and sizes under an allowed folder; nil for a path outside the scope.
    public func supervisorDiskUsage(path: String, depth: Int) async -> String? {
        let scope = diskScope
        let deadline = Date().addingTimeInterval(housekeeping.scanTime)
        guard !housekeeping.home.isEmpty, let directory = scope.resolve(path) else { return nil }
        let lines = await Task.detached { DiskListing.lines(of: directory, depth: depth, scope: scope, deadline: deadline) }.value
        return lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
    }

    // MARK: - Test hooks

    func useHousekeeping(home: String, scratchRoot: String, trash: @escaping @Sendable (URL) -> Bool) {
        configureHousekeeping(home: home)
        housekeeping.scratchRoot = scratchRoot
        housekeeping.trash = trash
    }
}
