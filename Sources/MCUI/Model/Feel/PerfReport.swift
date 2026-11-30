import Foundation

/// Where the window was during a second of performance diagnostics: what the summary line
/// says around the counts.
struct PerfContext: Equatable {
    /// The page shown (`sessions`, `home`, `project`, …).
    var page: String
    /// `remote` for a laptop on the Studio's link, `local` on the Studio itself.
    var link: String
    var display: DisplayInfo?
}

/// The window's size and backing scale, and its screen's refresh rate (`FrameMeter`).
struct DisplayInfo: Equatable {
    var size: CGSize
    var scale: CGFloat
    /// `NSScreen.maximumFramesPerSecond`: 120 on a ProMotion MacBook Pro, 60 on most displays.
    var framesPerSecond: Int

    /// One frame at the display's rate, in seconds.
    var frameBudget: TimeInterval {
        1 / Double(max(framesPerSecond, 1))
    }
}

/// One second of performance diagnostics as one line of `key=value` fields, in a fixed
/// order, with counted kinds sorted by name, so two lines read side by side.
enum PerfReport {
    @MainActor static func line(_ probe: RenderProbe, context: PerfContext) -> String {
        let frames = probe.frames
        let messages = probe.messages
        let display = context.display
        var fields = [
            "page=\(context.page)",
            "link=\(context.link)",
            "window=\(display.map { "\(Int($0.size.width))x\(Int($0.size.height))@\(format($0.scale, digits: 0))x" } ?? "-")",
            "display=\(display.map { "\($0.framesPerSecond)Hz" } ?? "-")",
            "budget=\(display.map { milliseconds($0.frameBudget) } ?? "-")",
            "frames=\(frames.count)",
            "overBudget=\(frames.overBudget)",
            "longest=\(milliseconds(frames.longest))",
            "layouts=\(probe.rootLayouts)",
            "layoutTime=\(milliseconds(probe.rootLayoutTime))",
            "minSizes=\(probe.minimumSizings)",
            "minSizeTime=\(milliseconds(probe.minimumSizingTime))",
            "scrolls=\(probe.scrollEvents)",
            "timelineApplies=\(probe.timelineUpdates)",
        ]
        fields.append("writes=" + counted(probe.writes.map { ($0.key.rawValue, $0.value) }))
        fields.append("bodies=" + counted(probe.counts.map { ($0.key.rawValue, $0.value) }))
        fields.append("sent=" + counted(messages.sent.map { ($0.key, $0.value) }))
        fields.append("received=" + counted(messages.received.map { ($0.key, $0.value) }))
        fields.append("items=\(messages.items)")
        fields.append("answerTime=" + listed(messages.answerTimes.map { ($0.key, milliseconds($0.value)) }))
        return fields.joined(separator: " ")
    }

    /// `name:count,…` sorted by name; `-` when nothing was counted.
    static func counted(_ pairs: [(String, Int)]) -> String {
        listed(pairs.map { ($0.0, "\($0.1)") })
    }

    static func listed(_ pairs: [(String, String)]) -> String {
        guard !pairs.isEmpty else { return "-" }
        return pairs.sorted { $0.0 < $1.0 }.map { "\($0.0):\($0.1)" }.joined(separator: ",")
    }

    static func milliseconds(_ seconds: TimeInterval) -> String {
        format(seconds * 1_000, digits: 1) + "ms"
    }

    static func milliseconds(_ duration: Duration) -> String {
        milliseconds(duration.timeInterval)
    }

    static func format(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }
}
