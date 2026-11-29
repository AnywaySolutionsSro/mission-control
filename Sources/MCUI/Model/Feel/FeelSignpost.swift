import Foundation
import os

/// Signposts on the budgeted paths of spec §8a, so Instruments shows each interval next to
/// its budget (subsystem `FeelSignpost.subsystem`, category `feel`). Names are static
/// strings: nothing a session says ever reaches the log.
public enum FeelSignpost {
    public static let subsystem = "Octopod"
    public static let category = "feel"

    private static let signposter = OSSignposter(subsystem: subsystem, category: category)

    /// Runs `body` inside an interval named `name`, and returns what it returns.
    public static func interval<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        let state = signposter.beginInterval(name)
        defer { signposter.endInterval(name, state) }
        return try body()
    }

    /// Marks one moment named `name`.
    public static func event(_ name: StaticString) {
        signposter.emitEvent(name)
    }
}
