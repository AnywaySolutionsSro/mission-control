import SwiftUI

/// Counts the `body` evaluations of the views the idle and streaming budgets watch (FEEL2),
/// for tests. A test puts one in the environment (`\.renderProbe`); without one (the app)
/// the views count nothing.
@MainActor
final class RenderProbe {
    enum Site: Hashable, Sendable {
        case sidebar, sessionsBoard, sessionView, conversationBody, conversationList, timelineRow
    }

    private(set) var counts: [Site: Int] = [:]

    func note(_ site: Site) {
        counts[site, default: 0] += 1
    }

    func count(_ site: Site) -> Int {
        counts[site] ?? 0
    }

    func reset() {
        counts = [:]
    }
}

extension EnvironmentValues {
    @Entry var renderProbe: RenderProbe?
}

/// Reads the model inside its own `body`: what `content` reads invalidates this view only,
/// never the view that built it. For a value that changes on its own clock (the time, the
/// link's round trip) inside a view that should not be drawn again for it.
struct ObservationScope<Content: View>: View {
    let content: () -> Content

    init(@ViewBuilder _ content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}
