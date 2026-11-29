import Darwin
import Dispatch
import Foundation

/// `--host-only`: the host without any window, until SIGTERM or SIGINT.
@MainActor
public enum HeadlessHost {
    /// `makeRuntime` builds the host for the launch's options and the executable's place: the
    /// app's entry point passes the one with the real system in it, a test one with fakes.
    ///
    /// Returns false for a normal (windowed) launch. Otherwise starts the headless host,
    /// which calls `exit` when it ends, and returns true: the caller then runs the main queue.
    public static func launch(
        options: Result<LaunchOptions, LaunchOptionsError>,
        executable: URL?,
        makeRuntime: @MainActor (LaunchOptions, URL?) -> HostRuntime,
        until terminated: @escaping @MainActor () async -> Void,
        report: @escaping @MainActor (String) -> Void,
        exit: @escaping @MainActor (Int32) -> Void
    ) -> Bool {
        let launch: LaunchOptions
        switch options {
        case .success(let parsed):
            guard parsed.hostOnly else { return false }
            launch = parsed
        case .failure(let error):
            report("octopod: \(error.message)")
            exit(2)
            return true
        }
        let runtime = makeRuntime(launch, executable)
        Task {
            exit(await run(runtime, until: terminated, report: report))
        }
        return true
    }

    /// Starts `runtime`, waits for `terminated`, then stops it and waits until the sessions'
    /// agents have stopped: the process exits next. Returns the exit status.
    public static func run(
        _ runtime: HostRuntime,
        until terminated: @MainActor () async -> Void,
        report: @MainActor (String) -> Void
    ) async -> Int32 {
        do {
            try await runtime.start()
        } catch {
            report("octopod: host failed to start: \(error.message)")
            return 1
        }
        await terminated()
        runtime.stop()
        await runtime.sessionsStopped()
        return 0
    }

    public static func standardError(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

/// Waiting for the signals that ask a process to end.
public enum TerminationSignals {
    @MainActor public static func waitForTermination() async {
        await wait(for: [SIGTERM, SIGINT])
    }

    /// Returns once any of `signals` arrives. Their default action (ending the process at
    /// once) is replaced, so the caller can clean up first.
    public static func wait(for signals: [Int32]) async {
        let box = SourceBox()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            box.queue.sync {
                box.sources = signals.map { number in
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: box.queue)
                    source.setEventHandler { box.fire(continuation) }
                    source.resume()
                    return source
                }
            }
        }
    }

    /// Keeps the sources alive and resumes the continuation once. Used only on `queue`.
    final class SourceBox: @unchecked Sendable {
        let queue = DispatchQueue(label: "octopod.signals")
        var sources: [any DispatchSourceSignal] = []
        private var fired = false

        func fire(_ continuation: CheckedContinuation<Void, Never>) {
            guard !fired else { return }
            fired = true
            sources.forEach { $0.cancel() }
            continuation.resume()
        }
    }
}
