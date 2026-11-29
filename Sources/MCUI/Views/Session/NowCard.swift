import MCProtocol
import SwiftUI

/// The floating card at the top of an open session: what the agent is doing now.
///
/// With a plan it shows a progress ring, the active step as its title and one chip per
/// step. Without one (Codex in v1, or Claude before its first plan) a status medallion
/// and a status sentence take their place, so the card still reads as finished.
/// The header line and the chips sit beside the title when they fit, else below it.
/// An idle session with work running in the background says so, and that the agent
/// continues when it ends (`BackgroundWorkView`).
struct NowCard: View {
    let now: NowModel
    let session: SessionRowModel
    /// The agent's model, when the host reports one.
    var modelName: String?
    /// How much of the context window is used (0…1), when the host reports it.
    var contextUsed: Double?
    let canInterrupt: Bool
    let onInterrupt: () -> Void
    /// Stops one background task; nil leaves Stop out.
    let onStopTask: ((String) -> Void)?
    @State private var backgroundExpanded: Bool

    init(
        now: NowModel, session: SessionRowModel, modelName: String? = nil, contextUsed: Double? = nil,
        canInterrupt: Bool, onInterrupt: @escaping () -> Void, onStopTask: ((String) -> Void)? = nil,
        backgroundExpanded: Bool = false
    ) {
        self.onStopTask = onStopTask
        self.now = now
        self.session = session
        self.modelName = modelName
        self.contextUsed = contextUsed
        self.canInterrupt = canInterrupt
        self.onInterrupt = onInterrupt
        _backgroundExpanded = State(initialValue: backgroundExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ViewThatFits(in: .horizontal) {
                oneRow
                stacked
            }
            if session.showsBackground {
                BackgroundWorkView(
                    tasks: session.backgroundTasks, agent: session.agent,
                    isExpanded: backgroundExpanded, onToggle: toggleBackground, onStop: onStopTask
                )
                .padding(.leading, Self.indicatorSize + Metrics.lg)
            }
        }
        .padding(.horizontal, Metrics.xl)
        .padding(.vertical, Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Now: " + title))
    }

    // MARK: Layouts

    private var oneRow: some View {
        HStack(spacing: Metrics.lg) {
            indicator
            heading(lineLimit: 1).fixedSize()
            Spacer(minLength: Metrics.md)
            if !now.steps.isEmpty {
                HStack(spacing: 6) { chips }.fixedSize()
            }
            interruptButton
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(spacing: Metrics.lg) {
                indicator
                heading(lineLimit: 2)
                Spacer(minLength: Metrics.md)
                interruptButton
            }
            if !now.steps.isEmpty {
                ChipFlow(spacing: 6) { chips }
                    .padding(.leading, Self.indicatorSize + Metrics.lg)
            }
        }
    }

    // MARK: Parts

    static let indicatorSize: CGFloat = 44

    @ViewBuilder private var indicator: some View {
        if session.showsBackground {
            BackgroundMedallion(diameter: Self.indicatorSize)
        } else if now.steps.isEmpty {
            StatusMedallion(status: session.status, diameter: Self.indicatorSize)
        } else {
            ProgressRing(done: now.doneCount, total: now.total, diameter: Self.indicatorSize)
        }
    }

    private func heading(lineLimit: Int) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(verbatim: caption)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
            Text(verbatim: title)
                .font(Typography.title.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(lineLimit)
                .truncationMode(.tail)
        }
    }

    private var chips: some View {
        ForEach(Array(now.steps.enumerated()), id: \.offset) { _, step in
            NowStepChip(step: step)
        }
    }

    private var interruptButton: some View {
        Button(action: interrupt) {
            PillLabel(title: "Interrupt", symbol: "stop.fill", key: nil)
        }
        .buttonStyle(PillStyle(kind: .outline))
        .disabled(!canInterrupt)
        .fixedSize()
        .help("Stop the agent's current turn")
    }

    func interrupt() {
        onInterrupt()
    }

    func toggleBackground() {
        backgroundExpanded.toggle()
    }

    private var caption: String {
        Self.caption(project: session.projectName, agent: session.agent, modelName: modelName, contextUsed: contextUsed)
    }

    private var title: String {
        Self.title(now: now, session: session)
    }

    // MARK: Text

    /// The active step, or a sentence for the session's status when no step is active.
    static func title(now: NowModel, status: SessionStatus) -> String {
        now.activeTitle ?? sentence(for: status)
    }

    /// The active step; else, for an idle session with background work, what runs; else
    /// the status sentence.
    static func title(now: NowModel, session: SessionRowModel) -> String {
        if let active = now.activeTitle { return active }
        guard session.showsBackground else { return sentence(for: session.status) }
        return BackgroundWorkView.title(kinds: session.backgroundTasks.map(\.kind))
    }

    /// What the card says when there is no active step.
    static func sentence(for status: SessionStatus) -> String {
        switch status {
        case .working: "Working…"
        case .waitingOnMe: "Waiting on you"
        case .idle: "Idle"
        case .done: "Ended"
        case .errored: "Stopped with an error"
        case .interrupted: "Interrupted by a restart"
        case .unknown: "Status unknown"
        }
    }

    /// "Now · project · Claude", then the model and the context use when known.
    static func caption(project: String, agent: AgentKind, modelName: String?, contextUsed: Double?) -> String {
        let context = contextUsed.map { "\(Int((min(1, max(0, $0)) * 100).rounded()))% context" }
        let parts = ["Now", project, AgentBadge.style(for: agent).label, modelName ?? "", context ?? ""]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The status in the ring's place when there is no plan: a tinted disc with the status's
/// symbol, in the `StatusChip` colours.
struct StatusMedallion: View {
    let status: SessionStatus
    let diameter: CGFloat

    var body: some View {
        let tone = StatusChip.style(for: status).tone
        Image(systemName: Self.symbol(for: status))
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tone.foreground)
            .frame(width: diameter, height: diameter)
            .background(tone.background, in: Circle())
            .accessibilityHidden(true)
    }

    static func symbol(for status: SessionStatus) -> String {
        switch status {
        case .working: "waveform"
        case .waitingOnMe: "hand.raised.fill"
        case .idle: "pause.fill"
        case .done: "checkmark"
        case .errored: "exclamationmark"
        case .interrupted: "arrow.counterclockwise"
        case .unknown: "questionmark"
        }
    }
}

/// One plan step: done green with ✓, active blue with ●, pending quiet. The mark is
/// always there besides the colour, so colour is never the only signal.
struct NowStepChip: View {
    let step: PlanStep

    static let maxWidth: CGFloat = 220

    var body: some View {
        let style = Self.style(for: step.state)
        HStack(spacing: 5) {
            if let symbol = style.symbol {
                Image(systemName: symbol).font(.system(size: style.symbolSize, weight: .bold))
            }
            Text(verbatim: step.title)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(Typography.secondary.weight(style.weight))
        .foregroundStyle(style.foreground)
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, 6)
        .background(style.background, in: Capsule())
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .help(step.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: step)))
    }

    struct Style: Equatable {
        let symbol: String?
        let symbolSize: CGFloat
        let foreground: Color
        let background: Color
        let weight: Font.Weight
    }

    static func style(for state: PlanStep.State) -> Style {
        switch state {
        case .done:
            Style(symbol: "checkmark", symbolSize: 9, foreground: Palette.success, background: Palette.successSoft, weight: .medium)
        case .active:
            Style(symbol: "circle.fill", symbolSize: 6, foreground: Palette.accent, background: Palette.accentSoft, weight: .semibold)
        case .pending:
            Style(symbol: nil, symbolSize: 0, foreground: Palette.textTertiary, background: Palette.neutralSoft, weight: .regular)
        }
    }

    /// "Build, done", "Crawl, in progress", "Report, pending".
    static func accessibilityLabel(for step: PlanStep) -> String {
        let state = switch step.state {
        case .done: "done"
        case .active: "in progress"
        case .pending: "pending"
        }
        return step.title + ", " + state
    }
}

/// Lays chips out left to right, wrapping onto new lines; a chip wider than the line is
/// narrowed to it (its text truncates).
struct ChipFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = Self.frames(sizes: Self.idealSizes(subviews), width: proposal.width ?? .infinity, spacing: spacing)
        return Self.bounds(of: frames)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = Self.frames(sizes: Self.idealSizes(subviews), width: bounds.width, spacing: spacing)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private static func idealSizes(_ subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    /// Where each chip goes: rows filled left to right, each row as tall as its tallest chip.
    static func frames(sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for size in sizes {
            let chipWidth = min(size.width, width)
            if x > 0, x + chipWidth > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: chipWidth, height: size.height))
            x += chipWidth + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return frames
    }

    static func bounds(of frames: [CGRect]) -> CGSize {
        CGSize(
            width: frames.map(\.maxX).max() ?? 0,
            height: frames.map(\.maxY).max() ?? 0
        )
    }
}
