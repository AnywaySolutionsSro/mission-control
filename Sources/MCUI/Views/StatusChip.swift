import MCProtocol
import SwiftUI

/// Chip colours. `signal` is only ever used for "waiting on you".
enum ChipTone {
    case signal, neutral, danger

    var foreground: Color {
        switch self {
        case .signal: Palette.signal
        case .neutral: Palette.textSecondary
        case .danger: Palette.danger
        }
    }

    var background: Color {
        switch self {
        case .signal: Palette.signalSoft
        case .neutral: Palette.neutralSoft
        case .danger: Palette.dangerSoft
        }
    }
}

/// A small capsule with an optional dot or symbol.
struct Chip: View {
    let text: String
    let tone: ChipTone
    var symbol: String?
    var uppercase = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            } else {
                Circle().frame(width: Metrics.dotSize, height: Metrics.dotSize)
            }
            Text(verbatim: uppercase ? text.uppercased() : text)
                .font(uppercase ? Typography.chip : Typography.small.weight(.semibold))
                .tracking(uppercase ? Typography.chipTracking : 0)
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, 3)
        .background(tone.background, in: Capsule())
    }
}

/// Which agent runs a session, always shown next to it: a monochrome glyph and label in a
/// quiet tone (never the signal colour).
struct AgentBadge: View {
    let agent: AgentKind

    var body: some View {
        let style = Self.style(for: agent)
        HStack(spacing: 3) {
            Image(systemName: style.symbol)
                .font(.system(size: 8.5, weight: .bold))
            Text(verbatim: style.label)
                .font(Typography.small.weight(.medium))
        }
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Palette.neutralSoft, in: Capsule())
        .fixedSize()
        .help(style.label + " session")
    }

    static func style(for agent: AgentKind) -> (label: String, symbol: String) {
        switch agent {
        case .claude: ("Claude", "asterisk")
        case .codex: ("Codex", "chevron.left.forwardslash.chevron.right")
        case .unknown: ("Agent", "questionmark")
        }
    }
}

/// A session's status: quiet, except amber for "waiting on you".
struct StatusChip: View {
    let status: SessionStatus

    var body: some View {
        let style = Self.style(for: status)
        Chip(text: style.label, tone: style.tone, symbol: style.symbol)
    }

    static func style(for status: SessionStatus) -> (label: String, tone: ChipTone, symbol: String?) {
        switch status {
        case .waitingOnMe: ("waiting on you", .signal, nil)
        case .working: ("working", .neutral, "waveform")
        case .idle: ("idle", .neutral, nil)
        case .done: ("done", .neutral, "checkmark")
        case .errored: ("errored", .danger, "exclamationmark")
        case .unknown: ("unknown", .neutral, nil)
        }
    }
}

/// The amber `WAITING 12m` chip on a card, ticking with the model's clock.
struct WaitingChip: View {
    let model: AppModel
    let since: Date

    var body: some View {
        Chip(
            text: "WAITING " + Age.format(from: since, to: model.now),
            tone: .signal,
            uppercase: true
        )
    }
}
