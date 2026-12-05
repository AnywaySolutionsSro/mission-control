import Foundation
import MCHost
import Observation

/// Performance diagnostics (Settings › General › Troubleshooting, off by default): while on,
/// the window counts what it does in a `RenderProbe` (frames, layout passes, observed-state
/// writes, `body` evaluations, scroll events, timeline applies, the host's messages) and
/// writes one summary line per second to `client-perf.log` in the app's log folder
/// (`PerfReport`). Off, there is no probe: every counting site is a nil check.
@MainActor
@Observable
public final class PerfDiagnostics {
    /// The log's name, its size cap and how many files rotate.
    public static let logName = "client-perf"
    static let logBytes = 1 << 20
    static let logFiles = 2
    static let interval: Duration = .seconds(1)

    /// The counters, while diagnostics are on.
    private(set) var probe: RenderProbe?
    /// Whether the running probe writes `client-perf.log` (not while the benchmark runs).
    private(set) var writesLog = true
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let makeWriter: @MainActor () -> ((String) -> Void)?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let link: @MainActor () -> String
    @ObservationIgnored private var reporting: Task<Void, Never>?
    /// Called each second with the probe, before it starts the next second (the laptop
    /// benchmark's per-second lines, `BenchmarkRun`).
    @ObservationIgnored var onSecond: (@MainActor (RenderProbe) -> Void)?

    /// - Parameters:
    ///   - makeWriter: where the lines go, made when diagnostics are turned on; nil (no log
    ///     folder) counts without writing.
    ///   - link: `remote` or `local`, asked each second.
    init(
        model: AppModel,
        makeWriter: @escaping @MainActor () -> ((String) -> Void)?,
        link: @escaping @MainActor () -> String,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.model = model
        self.makeWriter = makeWriter
        self.link = link
        self.sleep = sleep
    }

    /// Lines to `client-perf.log` in `directory` (two files of 1 MiB, rotated).
    static func logWriter(directory: URL) -> (String) -> Void {
        let file = RotatingLogFile(
            directory: directory, name: logName, maxBytes: logBytes, files: logFiles, onFailure: AppLog.hostMessage)
        return file.write
    }

    public var isOn: Bool { probe != nil }

    /// The summary line's `link`: a laptop on the Studio's link, or the Studio itself.
    static func linkName(isRemote: Bool) -> String {
        isRemote ? "remote" : "local"
    }

    /// Turns diagnostics on (a fresh probe, on the model too, and the once-a-second line) or
    /// off (no probe anywhere, no more lines). With `writesLog` false the counts are kept and
    /// delivered through `onSecond` only: nothing is written to `client-perf.log` (the laptop
    /// benchmark, which takes its data through `onSecond` and writes only to `~/octopod-loop/`).
    public func set(on: Bool, writesLog: Bool = true) {
        guard on != isOn else { return }
        reporting?.cancel()
        reporting = nil
        guard on else {
            probe = nil
            model.probe = nil
            return
        }
        let probe = RenderProbe()
        self.probe = probe
        model.probe = probe
        self.writesLog = writesLog
        let write = writesLog ? makeWriter() : nil
        reporting = Task { [weak self, sleep] in
            while (try? await sleep(Self.interval)) != nil, let self {
                self.report(probe, to: write)
            }
        }
    }

    /// Writes the second's line (when there is a log) and starts the next second.
    func report(_ probe: RenderProbe, to write: ((String) -> Void)?) {
        onSecond?(probe)
        write?(PerfReport.line(probe, context: context(probe)))
        probe.reset()
    }

    func context(_ probe: RenderProbe) -> PerfContext {
        let page = model.projectPage == nil ? String(describing: model.selection.area) : "project"
        return PerfContext(page: page, link: link(), display: probe.display)
    }
}
