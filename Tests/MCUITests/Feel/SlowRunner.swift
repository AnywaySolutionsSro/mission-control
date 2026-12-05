import Foundation

/// The hosted CI runner: a macOS VM that is slower than the Studio and draws through a
/// paravirtual GPU. `MC_SLOW_RUNNER=1` is set by `.github/workflows/ci.yml` and
/// `merge-gate.yml` only (docs/technical/testing.md, "Slow CI runner"). There the motion
/// and feel tests skip their frame-exact parts, which the Studio gate still runs.
enum SlowRunner {
    static var isSet: Bool { ProcessInfo.processInfo.environment["MC_SLOW_RUNNER"] == "1" }
}
